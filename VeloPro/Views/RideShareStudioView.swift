//
//  RideShareStudioView.swift
//  VeloPro
//
//  骑行海报工坊交互页（模板选择、底图快照缓存、照片 <=2400px 降采样构图与 @3x 导出）。
//

import PhotosUI
import SwiftUI
import UIKit

/// 骑行海报工坊交互页（建议以 `.fullScreenCover` 呈现，避免与照片构图下拉手势冲突）。
struct RideShareStudioView: View {
    private struct PosterShareSheetItem: Identifiable {
        let id = UUID()
        let fileURL: URL
    }

    private enum ExportActionKind {
        case saveToPhotos
        case shareSheet
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @Environment(RideSettingsStore.self) private var settingsStore

    let ride: RideRecord
    let initialTrackPoints: [TrackPoint]
    let trackStore: any TrackFileStoreProtocol
    let syncService: any RideSyncServiceProtocol
    let mapSnapshotService: RideShareMapSnapshotService

    @State private var trackPoints: [TrackPoint]
    @State private var trackPointsVersion = 0
    @State private var isLoadingTrack = false
    @State private var payload: RideSharePosterPayload
    @State private var configuration: RideSharePosterConfiguration
    @State private var preferredSurfaceTone: RideShareSurfaceTone = .paperLight

    // 当前画幅的地图快照缓存与加载态（切画幅与退出时及时释放旧画幅高分图，避免双份内存驻留）
    @State private var mapSnapshots: [RideSharePosterTemplate: UIImage] = [:]
    @State private var loadingMapTemplates: Set<RideSharePosterTemplate> = []
    @State private var mapLoadGeneration: UInt64 = 0

    // 照片选择状态（拖拽/缩放瞬态手势完全隔离在 RideShareInteractivePosterStageView 内部）
    @State private var selectedPhotoPickerItem: PhotosPickerItem?
    @State private var selectedPhoto: UIImage?
    @State private var isLoadingPhoto = false
    @State private var photoLoadTask: Task<Void, Never>?
    @State private var photoLoadGeneration: UInt64 = 0
    @State private var photoGestureResetToken = 0

    // 轻定制弹窗与导出反馈状态
    @State private var isPresentingMetricsSheet = false
    @State private var activeExportAction: ExportActionKind?
    @State private var didSaveToPhotos = false
    @State private var savedBannerResetTask: Task<Void, Never>?
    @State private var shareSheetItem: PosterShareSheetItem?
    @State private var pendingTemporaryShareURL: URL?
    @State private var isShowingPhotoPermissionAlert = false
    @State private var alertErrorMessage: String?

    init(
        ride: RideRecord,
        trackPoints: [TrackPoint] = [],
        fallbackDrivetrain: Di2DrivetrainConfig = .default1x52,
        trackStore: any TrackFileStoreProtocol = RideTrackFileStore.shared,
        syncService: any RideSyncServiceProtocol = RideSyncService.shared,
        mapSnapshotService: RideShareMapSnapshotService = .shared
    ) {
        self.ride = ride
        self.initialTrackPoints = trackPoints
        self.trackStore = trackStore
        self.syncService = syncService
        self.mapSnapshotService = mapSnapshotService

        let initialPayload = RideSharePosterPayload.build(
            from: ride,
            trackPoints: trackPoints,
            fallbackDrivetrain: fallbackDrivetrain
        )
        let initialConfig = RideSharePosterConfiguration.defaultConfiguration(
            for: initialPayload,
            template: .satelliteEditorial,
            aspectRatio: .portrait4x5
        )
        _trackPoints = State(initialValue: trackPoints)
        _payload = State(initialValue: initialPayload)
        _configuration = State(initialValue: initialConfig)
    }

    private var isExporting: Bool {
        activeExportAction != nil
    }

    private var isExportBlocked: Bool {
        isExporting || isLoadingTrack || isLoadingPhoto
    }

    private var isPhotoFramingEnabled: Bool {
        configuration.template == .photoStory && selectedPhoto != nil
    }

    private var hasCustomPhotoFraming: Bool {
        abs(configuration.clampedPhotoScale - RideSharePhotoFraming.minScale) > 0.01
            || abs(configuration.safePhotoOffset.width) > 0.5
            || abs(configuration.safePhotoOffset.height) > 0.5
    }

    private var currentMapImage: UIImage? {
        mapSnapshots[configuration.template]
    }

    private var isLoadingCurrentMapSnapshot: Bool {
        guard configuration.template.requiredMapSnapshotStyle != nil else { return false }
        guard currentMapImage == nil else { return false }
        return isLoadingTrack || loadingMapTemplates.contains(configuration.template)
    }

    private var mapLoadTaskID: String {
        "\(ride.id.uuidString)_\(configuration.aspectRatio.rawValue)_\(trackPointsVersion)"
    }

    var body: some View {
        VStack(spacing: 0) {
            topNavigationBar
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 10)

            posterStageSection
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 22)
                .padding(.vertical, 6)

            VStack(spacing: 12) {
                RideShareTemplateStripView(
                    payload: payload,
                    selectedTemplate: configuration.template,
                    aspectRatio: configuration.aspectRatio,
                    preferredSurfaceTone: preferredSurfaceTone,
                    selectedMetrics: configuration.selectedMetrics,
                    showsWatermark: configuration.showsWatermark,
                    mapSnapshots: mapSnapshots,
                    userPhoto: selectedPhoto,
                    onSelect: selectTemplate
                )
                .equatable()
                .disabled(isExporting)

                customizationToolbar
                    .padding(.horizontal, 16)
                    .disabled(isExporting)

                bottomActionButtons
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
            }
            .padding(.top, 10)
        }
        .background(VeloPalette.canvasBackground.ignoresSafeArea())
        .task(id: ride.id) {
            await ensureTrackPointsLoadedIfNeeded()
        }
        .task(id: mapLoadTaskID) {
            await preloadMapSnapshots(for: configuration.aspectRatio)
        }
        .onChange(of: selectedPhotoPickerItem) { _, newItem in
            photoLoadTask?.cancel()
            photoLoadTask = nil
            guard let newItem else { return }
            photoLoadTask = Task {
                await loadPickedPhoto(from: newItem)
            }
        }
        .onDisappear {
            savedBannerResetTask?.cancel()
            savedBannerResetTask = nil
            photoLoadTask?.cancel()
            photoLoadTask = nil
            mapSnapshots.removeAll(keepingCapacity: false)
            loadingMapTemplates.removeAll(keepingCapacity: false)
            cleanupPendingShareFile()
        }
        .sheet(isPresented: $isPresentingMetricsSheet) {
            RideShareMetricsPickerSheet(
                payload: payload,
                template: configuration.template,
                selectedMetrics: $configuration.selectedMetrics
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(
            item: $shareSheetItem,
            onDismiss: {
                cleanupPendingShareFile()
            }
        ) { item in
            ActivityShareSheet(fileURL: item.fileURL)
        }
        .alert("需要相册写入权限", isPresented: $isShowingPhotoPermissionAlert) {
            Button("前往设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请在系统设置中开启相册写入权限。")
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { alertErrorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        alertErrorMessage = nil
                    }
                }
            )
        ) {
            Button("确定", role: .cancel) {
                alertErrorMessage = nil
            }
        } message: {
            Text(alertErrorMessage ?? "")
        }
    }

    // MARK: - 1. 顶部极简栏

    private var topNavigationBar: some View {
        ZStack {
            Text("分享海报")
                .font(VeloTypography.sectionTitle(size: 16))
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)

            HStack(spacing: 4) {
                Button {
                    HapticFeedback.light()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeloPalette.primaryText)
                        .frame(width: 34, height: 34)
                        .background(VeloPalette.cardSurface, in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(VeloPalette.hairline, lineWidth: 0.5)
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.veloTactilePress)
                .accessibilityLabel("关闭海报工坊")

                Spacer(minLength: 8)

                HStack(spacing: 0) {
                    Button {
                        toggleAspectRatio()
                    } label: {
                        Text(configuration.aspectRatio.displayName)
                            .font(VeloTypography.caption(size: 12.5, weight: .semibold))
                            .foregroundStyle(VeloPalette.primaryText)
                            .rideShareCapsuleChrome(horizontalPadding: 10, minWidth: 44, height: 32)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress)
                    .disabled(isExporting)
                    .accessibilityLabel("切换海报画幅，当前 \(configuration.aspectRatio.displayName)")

                    Button {
                        toggleWatermark()
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(configuration.showsWatermark ? VeloPalette.accent : VeloPalette.secondaryText.opacity(0.35))
                                .frame(width: 5, height: 5)
                            Text("水印")
                                .font(VeloTypography.caption(size: 12.5, weight: .medium))
                                .foregroundStyle(
                                    configuration.showsWatermark
                                        ? VeloPalette.primaryText
                                        : VeloPalette.secondaryText
                                )
                        }
                        .rideShareCapsuleChrome(horizontalPadding: 10, height: 32)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.veloTactilePress)
                    .disabled(isExporting)
                    .accessibilityLabel(configuration.showsWatermark ? "隐藏品牌水印" : "显示品牌水印")
                }
            }
        }
        .frame(minHeight: 44)
    }

    // MARK: - 2. 主预览舞台

    private var posterStageSection: some View {
        RideShareInteractivePosterStageView(
            payload: payload,
            configuration: $configuration,
            mapImage: currentMapImage,
            userPhoto: selectedPhoto,
            selectedPhotoPickerItem: $selectedPhotoPickerItem,
            isLoadingPhoto: isLoadingPhoto,
            isLoadingMapSnapshot: isLoadingCurrentMapSnapshot,
            colorScheme: colorScheme,
            resetGestureToken: photoGestureResetToken
        )
    }

    // MARK: - 3. 轻量定制栏

    private var customizationToolbar: some View {
        ViewThatFits(in: .horizontal) {
            customizationPillsRow
                .frame(maxWidth: .infinity, alignment: .center)

            ScrollView(.horizontal, showsIndicators: false) {
                customizationPillsRow
            }
        }
    }

    private var customizationPillsRow: some View {
        let loadingPhoto = isLoadingPhoto
        let hasPhoto = selectedPhoto != nil
        let showsPhotoPicker = configuration.template == .photoStory || hasPhoto

        return HStack(spacing: 8) {
            if showsPhotoPicker {
                PhotosPicker(
                    selection: $selectedPhotoPickerItem,
                    matching: .images,
                    photoLibrary: .shared()
                ) {
                    RideSharePhotoPickerLabelView(
                        isLoading: loadingPhoto,
                        hasSelectedPhoto: hasPhoto
                    )
                }
                .disabled(isLoadingPhoto)
            }

            if selectedPhoto != nil {
                pillToolbarButton(
                    horizontalPadding: 11,
                    accessibilityLabel: "清除已选照片",
                    action: clearSelectedPhoto
                ) {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                        Text("清除")
                            .font(VeloTypography.body(size: 13, weight: .medium))
                    }
                    .foregroundStyle(VeloPalette.secondaryText)
                }
            }

            if isPhotoFramingEnabled && hasCustomPhotoFraming {
                pillToolbarButton(
                    horizontalPadding: 11,
                    accessibilityLabel: "复位照片构图",
                    action: resetPhotoFramingWithAnimation
                ) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("复位")
                            .font(VeloTypography.body(size: 13, weight: .medium))
                    }
                    .foregroundStyle(VeloPalette.primaryText)
                }
            }

            if configuration.template.supportsSurfaceTone {
                pillToolbarButton(
                    horizontalPadding: 13,
                    accessibilityLabel: "切换纯白与碳黑画布，当前 \(preferredSurfaceTone.displayName)",
                    action: toggleSurfaceTone
                ) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(
                                preferredSurfaceTone == .paperLight
                                    ? Color.white
                                    : Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0)
                            )
                            .frame(width: 13, height: 13)
                            .overlay {
                                Circle()
                                    .strokeBorder(
                                        preferredSurfaceTone == .paperLight
                                            ? Color.black.opacity(0.22)
                                            : Color.white.opacity(0.35),
                                        lineWidth: 0.75
                                    )
                            }
                        Text(preferredSurfaceTone.displayName)
                            .font(VeloTypography.body(size: 13, weight: .medium))
                            .foregroundStyle(VeloPalette.primaryText)
                    }
                }
            }

            pillToolbarButton(
                horizontalPadding: 13,
                accessibilityLabel: "选择海报展示的数据项",
                action: {
                    HapticFeedback.light()
                    isPresentingMetricsSheet = true
                }
            ) {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("数据项")
                        .font(VeloTypography.body(size: 13, weight: .medium))
                }
                .foregroundStyle(VeloPalette.primaryText)
            }
        }
    }

    private func pillToolbarButton<Label: View>(
        horizontalPadding: CGFloat,
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .rideShareCapsuleChrome(horizontalPadding: horizontalPadding, height: 36)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.veloTactilePress)
        .accessibilityLabel(accessibilityLabel)
    }

    // MARK: - 4. 底部双主操作按钮

    private var bottomActionButtons: some View {
        HStack(spacing: 12) {
            Button {
                Task {
                    await handleSaveToPhotoLibrary()
                }
            } label: {
                HStack(spacing: 7) {
                    if activeExportAction == .saveToPhotos {
                        ProgressView()
                            .controlSize(.small)
                        Text("保存中")
                    } else if didSaveToPhotos {
                        Image(systemName: "checkmark")
                            .font(.system(size: 14, weight: .bold))
                        Text("已保存")
                    } else {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 14, weight: .semibold))
                        Text("保存相册")
                    }
                }
                .font(VeloTypography.body(size: 15, weight: .semibold))
                .foregroundStyle(didSaveToPhotos ? VeloPalette.statusGreen : VeloPalette.primaryText)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(VeloPalette.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            didSaveToPhotos
                                ? VeloPalette.statusGreen.opacity(0.45)
                                : VeloPalette.hairline,
                            lineWidth: 0.75
                        )
                }
            }
            .buttonStyle(.veloTactilePress)
            .disabled(isExportBlocked)
            .opacity(isExportBlocked && !isExporting ? 0.55 : 1.0)

            Button {
                Task {
                    await handleSharePoster()
                }
            } label: {
                HStack(spacing: 7) {
                    if activeExportAction == .shareSheet {
                        ProgressView()
                            .controlSize(.small)
                            .tint(VeloPalette.accentForeground)
                        Text("生成中")
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                        Text("分享")
                    }
                }
                .font(VeloTypography.body(size: 15, weight: .semibold))
                .foregroundStyle(VeloPalette.accentForeground)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(VeloPalette.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.veloTactilePress)
            .disabled(isExportBlocked)
            .opacity(isExportBlocked && !isExporting ? 0.55 : 1.0)
        }
    }

    // MARK: - 交互动作

    private func selectTemplate(_ template: RideSharePosterTemplate) {
        guard !isExporting, configuration.template != template else { return }
        HapticFeedback.selection()
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            configuration.selectTemplate(template, preferredSurfaceTone: preferredSurfaceTone)
        }
    }

    private func toggleAspectRatio() {
        guard !isExporting else { return }
        HapticFeedback.selection()
        let nextRatio: RideShareAspectRatio = configuration.aspectRatio == .portrait4x5 ? .story9x16 : .portrait4x5
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            configuration.aspectRatio = nextRatio
            configuration.clampPhotoFraming(photoSize: selectedPhoto?.size)
        }
    }

    private func toggleWatermark() {
        guard !isExporting else { return }
        HapticFeedback.selection()
        withAnimation(.easeInOut(duration: 0.18)) {
            configuration.showsWatermark.toggle()
        }
    }

    private func toggleSurfaceTone() {
        guard !isExporting else { return }
        HapticFeedback.selection()
        let nextTone: RideShareSurfaceTone = preferredSurfaceTone == .paperLight ? .carbonDark : .paperLight
        preferredSurfaceTone = nextTone
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            configuration.surfaceTone = nextTone
        }
    }

    private func clearSelectedPhoto() {
        HapticFeedback.light()
        photoLoadTask?.cancel()
        photoLoadTask = nil
        photoLoadGeneration &+= 1
        isLoadingPhoto = false
        selectedPhotoPickerItem = nil
        photoGestureResetToken &+= 1
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            selectedPhoto = nil
            configuration.resetPhotoFraming()
        }
    }

    private func resetPhotoFramingWithAnimation() {
        HapticFeedback.light()
        photoGestureResetToken &+= 1
        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            configuration.resetPhotoFraming()
        }
    }

    // MARK: - 轨迹补拉与地图快照后台预热

    private func ensureTrackPointsLoadedIfNeeded() async {
        guard trackPoints.isEmpty, ride.trackPointCount > 0 else { return }

        isLoadingTrack = true
        defer { isLoadingTrack = false }

        let relativePath = ride.trackFileRelativePath
        let canonicalPath = trackStore.relativePath(for: ride.id)
        let expectedCount = ride.trackPointCount
        let store = trackStore

        var loaded = await Task.detached(priority: .userInitiated) { () -> [TrackPoint]? in
            if !relativePath.isEmpty,
               let points = try? await store.loadTrackPoints(relativePath: relativePath),
               !points.isEmpty {
                return points
            }
            if canonicalPath != relativePath,
               let points = try? await store.loadTrackPoints(relativePath: canonicalPath),
               !points.isEmpty {
                return points
            }
            return nil
        }.value

        if (loaded == nil || loaded?.isEmpty == true),
           expectedCount > 0,
           settingsStore.settings.hasConfiguredServer {
            loaded = try? await syncService.fetchTracksIfNeeded(
                for: ride,
                settings: settingsStore.settings
            )
        }

        guard !Task.isCancelled, let loaded, !loaded.isEmpty else { return }
        trackPoints = loaded
        payload = RideSharePosterPayload.build(
            from: ride,
            trackPoints: loaded,
            fallbackDrivetrain: settingsStore.settings.di2DrivetrainConfig
        )
        configuration.sanitizeSelectedMetrics(
            availableMetrics: payload.availableMetrics,
            fallbackDefaults: payload.defaultSelectedMetrics
        )
        trackPointsVersion += 1
    }

    private func preloadMapSnapshots(for aspectRatio: RideShareAspectRatio) async {
        mapLoadGeneration &+= 1
        let generation = mapLoadGeneration
        let mapTemplates = RideSharePosterTemplate.allCases.filter { $0.requiredMapSnapshotStyle != nil }

        // 切画幅时清空旧画幅的 View 层引用，仅保留当前画幅的同步缓存命中结果，避免双份高分图常驻内存
        var currentRatioSnapshots: [RideSharePosterTemplate: UIImage] = [:]
        var missingTemplates: [RideSharePosterTemplate] = []
        for template in mapTemplates {
            guard let style = template.requiredMapSnapshotStyle else { continue }
            let targetSize = template.mapSnapshotSize(for: aspectRatio)
            if let cached = mapSnapshotService.cachedSnapshot(
                rideID: ride.id,
                updatedAt: ride.updatedAt,
                style: style,
                aspectRatio: aspectRatio,
                framing: template.mapFraming,
                targetSize: targetSize,
                scale: aspectRatio.exportScale
            ) {
                currentRatioSnapshots[template] = cached
            } else {
                missingTemplates.append(template)
            }
        }
        mapSnapshots = currentRatioSnapshots

        guard !missingTemplates.isEmpty, trackPoints.count >= 2 else {
            if !Task.isCancelled, mapLoadGeneration == generation {
                loadingMapTemplates.removeAll(keepingCapacity: false)
            }
            return
        }

        loadingMapTemplates = Set(missingTemplates)
        defer {
            if !Task.isCancelled, mapLoadGeneration == generation {
                for template in missingTemplates {
                    loadingMapTemplates.remove(template)
                }
            }
        }

        let points = trackPoints
        let rideID = ride.id
        let updatedAt = ride.updatedAt
        let service = mapSnapshotService

        await withTaskGroup(of: (RideSharePosterTemplate, UIImage?).self) { group in
            for template in missingTemplates {
                guard let style = template.requiredMapSnapshotStyle else { continue }
                let framing = template.mapFraming
                let targetSize = template.mapSnapshotSize(for: aspectRatio)
                let scale = aspectRatio.exportScale

                group.addTask {
                    let image = await service.snapshot(
                        rideID: rideID,
                        updatedAt: updatedAt,
                        trackPoints: points,
                        style: style,
                        aspectRatio: aspectRatio,
                        framing: framing,
                        targetSize: targetSize,
                        scale: scale
                    )
                    return (template, image)
                }
            }

            for await (template, image) in group {
                guard !Task.isCancelled,
                      mapLoadGeneration == generation,
                      configuration.aspectRatio == aspectRatio else {
                    continue
                }
                loadingMapTemplates.remove(template)
                guard let image else { continue }
                withAnimation(.easeInOut(duration: 0.24)) {
                    mapSnapshots[template] = image
                }
            }
        }
    }

    // MARK: - 照片后台安全降采样加载

    private func loadPickedPhoto(from item: PhotosPickerItem) async {
        photoLoadGeneration &+= 1
        let generation = photoLoadGeneration
        isLoadingPhoto = true
        defer {
            if photoLoadGeneration == generation {
                isLoadingPhoto = false
            }
        }

        do {
            guard let data = try await item.loadTransferable(type: Data.self), !data.isEmpty else {
                guard !Task.isCancelled, photoLoadGeneration == generation else { return }
                selectedPhotoPickerItem = nil
                alertErrorMessage = "无法读取照片，请重试。"
                return
            }

            let decoded = await Task.detached(priority: .userInitiated) {
                RideSharePhotoDownsampler.decodeAndNormalize(
                    from: data,
                    maxPixelDimension: RideSharePhotoDownsampler.defaultMaxPixelDimension
                )
            }.value

            guard !Task.isCancelled, photoLoadGeneration == generation else { return }
            guard let decoded else {
                selectedPhotoPickerItem = nil
                alertErrorMessage = "照片格式不支持。"
                return
            }

            photoGestureResetToken &+= 1

            HapticFeedback.light()
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                selectedPhoto = decoded
                configuration.resetPhotoFraming()
                if configuration.template != .photoStory {
                    configuration.selectTemplate(.photoStory, preferredSurfaceTone: preferredSurfaceTone)
                }
            }
        } catch {
            guard !Task.isCancelled, photoLoadGeneration == generation else { return }
            selectedPhotoPickerItem = nil
            alertErrorMessage = "读取照片失败，请重试。"
        }
    }

    // MARK: - @3x 渲染、存相册与系统分享

    private func resolveMapImageForExport(for snapshotConfig: RideSharePosterConfiguration) async -> UIImage? {
        if configuration.aspectRatio == snapshotConfig.aspectRatio,
           let existing = mapSnapshots[snapshotConfig.template] {
            return existing
        }
        guard let style = snapshotConfig.template.requiredMapSnapshotStyle,
              trackPoints.count >= 2 else {
            return nil
        }

        let targetSize = snapshotConfig.template.mapSnapshotSize(for: snapshotConfig.aspectRatio)
        let rendered = await mapSnapshotService.snapshot(
            rideID: ride.id,
            updatedAt: ride.updatedAt,
            trackPoints: trackPoints,
            style: style,
            aspectRatio: snapshotConfig.aspectRatio,
            framing: snapshotConfig.template.mapFraming,
            targetSize: targetSize,
            scale: snapshotConfig.aspectRatio.exportScale
        )
        if let rendered, configuration.aspectRatio == snapshotConfig.aspectRatio {
            mapSnapshots[snapshotConfig.template] = rendered
        }
        return rendered
    }

    private func handleSaveToPhotoLibrary() async {
        guard !isExportBlocked else { return }
        let snapshotConfig = configuration
        let snapshotPayload = payload
        let snapshotPhoto = selectedPhoto
        activeExportAction = .saveToPhotos
        defer { activeExportAction = nil }

        do {
            let mapImage = await resolveMapImageForExport(for: snapshotConfig)
            let exportResult = try await RideSharePosterExporter.renderPosterAsync(
                payload: snapshotPayload,
                configuration: snapshotConfig,
                mapImage: mapImage,
                userPhoto: snapshotPhoto
            )
            try await RideSharePosterExporter.saveToPhotoLibrary(pngData: exportResult.pngData)
            guard !Task.isCancelled else { return }

            HapticFeedback.success()
            withAnimation(.easeInOut(duration: 0.2)) {
                didSaveToPhotos = true
            }
            savedBannerResetTask?.cancel()
            savedBannerResetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.8))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    didSaveToPhotos = false
                }
            }
        } catch let exportError as RideSharePosterExportError {
            guard !Task.isCancelled else { return }
            if exportError == .photoLibraryUnauthorized {
                isShowingPhotoPermissionAlert = true
            } else {
                alertErrorMessage = exportError.localizedDescription
            }
        } catch {
            guard !Task.isCancelled else { return }
            alertErrorMessage = "保存失败，请重试。"
        }
    }

    private func handleSharePoster() async {
        guard !isExportBlocked else { return }
        let snapshotConfig = configuration
        let snapshotPayload = payload
        let snapshotPhoto = selectedPhoto
        activeExportAction = .shareSheet
        defer { activeExportAction = nil }

        do {
            let mapImage = await resolveMapImageForExport(for: snapshotConfig)
            let exportResult = try await RideSharePosterExporter.renderPosterAsync(
                payload: snapshotPayload,
                configuration: snapshotConfig,
                mapImage: mapImage,
                userPhoto: snapshotPhoto
            )
            let pngData = exportResult.pngData
            let rideDate = ride.startDate
            let fileURL = try await Task.detached(priority: .userInitiated) {
                try RideSharePosterExporter.writeTemporaryPNGFile(pngData, date: rideDate)
            }.value

            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }

            cleanupPendingShareFile()
            pendingTemporaryShareURL = fileURL
            HapticFeedback.light()
            shareSheetItem = PosterShareSheetItem(fileURL: fileURL)
        } catch let exportError as RideSharePosterExportError {
            guard !Task.isCancelled else { return }
            alertErrorMessage = exportError.localizedDescription
        } catch {
            guard !Task.isCancelled else { return }
            alertErrorMessage = "生成失败，请重试。"
        }
    }

    private func cleanupPendingShareFile() {
        guard let url = pendingTemporaryShareURL else { return }
        pendingTemporaryShareURL = nil
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - 独立照片手势隔离舞台（120Hz 拖拽/缩放仅重绘当前预览画布，绝不穿透重建外层与模板条）

private struct RideShareInteractivePosterStageView: View {
    let payload: RideSharePosterPayload
    @Binding var configuration: RideSharePosterConfiguration
    let mapImage: UIImage?
    let userPhoto: UIImage?
    @Binding var selectedPhotoPickerItem: PhotosPickerItem?
    let isLoadingPhoto: Bool
    let isLoadingMapSnapshot: Bool
    let colorScheme: ColorScheme
    let resetGestureToken: Int

    @State private var posterPreviewSize: CGSize = RideShareAspectRatio.portrait4x5.canvasSize
    @State private var gestureBaseTransform: RideSharePhotoTransform?
    @GestureState private var dragTranslation: CGSize = .zero
    @GestureState private var pinchMagnification: CGFloat = 1.0
    @GestureState private var isDragActive = false
    @GestureState private var isPinchActive = false

    private var isPhotoFramingEnabled: Bool {
        configuration.template == .photoStory && userPhoto != nil
    }

    private var isGestureActive: Bool {
        isDragActive || isPinchActive
    }

    private var renderedConfiguration: RideSharePosterConfiguration {
        guard isGestureActive else { return configuration }
        let base = gestureBaseTransform ?? RideSharePhotoTransform(
            scale: configuration.photoScale,
            offset: configuration.photoOffset
        )
        let liveTransform = RideSharePhotoFraming.applyingInteraction(
            base: base,
            previewTranslation: dragTranslation,
            magnification: pinchMagnification,
            previewSize: posterPreviewSize,
            photoSize: userPhoto?.size,
            canvasSize: configuration.aspectRatio.canvasSize
        )
        var copy = configuration
        copy.photoScale = liveTransform.scale
        copy.photoOffset = liveTransform.offset
        return copy
    }

    var body: some View {
        ZStack {
            RideSharePosterScaledPreview(
                payload: payload,
                configuration: renderedConfiguration,
                mapImage: mapImage,
                userPhoto: userPhoto
            )
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                if newSize.width > 10, newSize.height > 10 {
                    posterPreviewSize = newSize
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark
                            ? Color.white.opacity(0.10)
                            : Color.black.opacity(0.07),
                        lineWidth: 0.5
                    )
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.55 : 0.16),
                radius: 22,
                x: 0,
                y: 10
            )
            .overlay {
                if configuration.template == .photoStory && userPhoto == nil {
                    PhotosPicker(
                        selection: $selectedPhotoPickerItem,
                        matching: .images,
                        photoLibrary: .shared()
                    ) {
                        RideShareEmptyPhotoPromptLabelView(isLoading: isLoadingPhoto)
                    }
                    .disabled(isLoadingPhoto)
                    .buttonStyle(.plain)
                    .offset(y: -26)
                }
            }
            .overlay(alignment: .bottom) {
                if isLoadingMapSnapshot {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                        Text("加载底图")
                            .font(VeloTypography.caption(size: 11, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.9))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.58), in: Capsule())
                    .padding(.bottom, 14)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(photoDragGesture)
            .simultaneousGesture(photoMagnifyGesture)
            .onTapGesture(count: 2) {
                guard isPhotoFramingEnabled else { return }
                HapticFeedback.light()
                resetTransientState()
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    configuration.resetPhotoFraming()
                }
            }
            .onChange(of: resetGestureToken) { _, _ in
                gestureBaseTransform = nil
            }
            .onChange(of: isGestureActive) { _, active in
                if !active {
                    gestureBaseTransform = nil
                }
            }
            .accessibilityLabel("海报预览，\(configuration.template.displayName)，\(configuration.aspectRatio.displayName)")
        }
    }

    private var photoDragGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($isDragActive) { _, state, _ in
                guard isPhotoFramingEnabled else { return }
                state = true
            }
            .updating($dragTranslation) { value, state, _ in
                guard isPhotoFramingEnabled else { return }
                state = value.translation
            }
            .onChanged { _ in
                guard isPhotoFramingEnabled else { return }
                if gestureBaseTransform == nil {
                    gestureBaseTransform = RideSharePhotoTransform(
                        scale: configuration.photoScale,
                        offset: configuration.photoOffset
                    )
                }
            }
            .onEnded { value in
                guard isPhotoFramingEnabled else { return }
                let base = gestureBaseTransform ?? RideSharePhotoTransform(
                    scale: configuration.photoScale,
                    offset: configuration.photoOffset
                )
                if isPinchActive {
                    gestureBaseTransform = RideSharePhotoFraming.bakingCompletedDrag(
                        base: base,
                        previewTranslation: value.translation,
                        activeMagnification: pinchMagnification,
                        previewSize: posterPreviewSize,
                        photoSize: userPhoto?.size,
                        canvasSize: configuration.aspectRatio.canvasSize
                    )
                } else {
                    let finalTransform = RideSharePhotoFraming.applyingInteraction(
                        base: base,
                        previewTranslation: value.translation,
                        magnification: 1.0,
                        previewSize: posterPreviewSize,
                        photoSize: userPhoto?.size,
                        canvasSize: configuration.aspectRatio.canvasSize
                    )
                    configuration.photoScale = finalTransform.scale
                    configuration.photoOffset = finalTransform.offset
                    gestureBaseTransform = nil
                }
            }
    }

    private var photoMagnifyGesture: some Gesture {
        MagnifyGesture()
            .updating($isPinchActive) { _, state, _ in
                guard isPhotoFramingEnabled else { return }
                state = true
            }
            .updating($pinchMagnification) { value, state, _ in
                guard isPhotoFramingEnabled else { return }
                state = value.magnification
            }
            .onChanged { _ in
                guard isPhotoFramingEnabled else { return }
                if gestureBaseTransform == nil {
                    gestureBaseTransform = RideSharePhotoTransform(
                        scale: configuration.photoScale,
                        offset: configuration.photoOffset
                    )
                }
            }
            .onEnded { value in
                guard isPhotoFramingEnabled else { return }
                let base = gestureBaseTransform ?? RideSharePhotoTransform(
                    scale: configuration.photoScale,
                    offset: configuration.photoOffset
                )
                if isDragActive {
                    gestureBaseTransform = RideSharePhotoFraming.bakingCompletedMagnification(
                        base: base,
                        magnification: value.magnification,
                        previewSize: posterPreviewSize,
                        photoSize: userPhoto?.size,
                        canvasSize: configuration.aspectRatio.canvasSize
                    )
                } else {
                    let finalTransform = RideSharePhotoFraming.applyingInteraction(
                        base: base,
                        previewTranslation: .zero,
                        magnification: value.magnification,
                        previewSize: posterPreviewSize,
                        photoSize: userPhoto?.size,
                        canvasSize: configuration.aspectRatio.canvasSize
                    )
                    configuration.photoScale = finalTransform.scale
                    configuration.photoOffset = finalTransform.offset
                    gestureBaseTransform = nil
                }
            }
    }

    private func resetTransientState() {
        gestureBaseTransform = nil
    }
}

// MARK: - 独立 7 套所见即所得模板横向选择器（Equatable 精确拦截无效重绘 + 轻量栅格化缩略图）

private struct RideShareTemplateStripView: View, Equatable {
    let payload: RideSharePosterPayload
    let selectedTemplate: RideSharePosterTemplate
    let aspectRatio: RideShareAspectRatio
    let preferredSurfaceTone: RideShareSurfaceTone
    let selectedMetrics: [RideShareMetricKind]
    let showsWatermark: Bool
    let mapSnapshots: [RideSharePosterTemplate: UIImage]
    let userPhoto: UIImage?
    let onSelect: (RideSharePosterTemplate) -> Void

    static func == (lhs: RideShareTemplateStripView, rhs: RideShareTemplateStripView) -> Bool {
        guard lhs.payload == rhs.payload,
              lhs.selectedTemplate == rhs.selectedTemplate,
              lhs.aspectRatio == rhs.aspectRatio,
              lhs.preferredSurfaceTone == rhs.preferredSurfaceTone,
              lhs.selectedMetrics == rhs.selectedMetrics,
              lhs.showsWatermark == rhs.showsWatermark,
              lhs.userPhoto === rhs.userPhoto,
              lhs.mapSnapshots.count == rhs.mapSnapshots.count else {
            return false
        }
        for (key, lhsImage) in lhs.mapSnapshots {
            guard rhs.mapSnapshots[key] === lhsImage else { return false }
        }
        return true
    }

    private let thumbnailHeight: CGFloat = 72

    private var thumbnailWidth: CGFloat {
        (thumbnailHeight * aspectRatio.widthToHeightRatio).rounded()
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(RideSharePosterTemplate.allCases) { template in
                        let isSelected = template == selectedTemplate
                        let thumbConfig = RideSharePosterConfiguration(
                            template: template,
                            aspectRatio: aspectRatio,
                            surfaceTone: template.supportsSurfaceTone
                                ? preferredSurfaceTone
                                : template.defaultSurfaceTone,
                            selectedMetrics: selectedMetrics,
                            showsWatermark: showsWatermark,
                            photoScale: RideSharePhotoFraming.minScale,
                            photoOffset: .zero
                        )

                        Button {
                            onSelect(template)
                        } label: {
                            VStack(spacing: 6) {
                                RideSharePosterScaledPreview(
                                    payload: payload,
                                    configuration: thumbConfig,
                                    mapImage: mapSnapshots[template],
                                    userPhoto: template == .photoStory ? userPhoto : nil
                                )
                                .frame(width: thumbnailWidth, height: thumbnailHeight)
                                .drawingGroup(opaque: true)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(VeloPalette.hairline, lineWidth: 0.5)
                                }
                                .padding(3)
                                .background(
                                    VeloPalette.canvasBackground,
                                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                )
                                .overlay {
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? VeloPalette.accent : Color.clear,
                                            lineWidth: 2
                                        )
                                }

                                Text(template.displayName)
                                    .font(VeloTypography.caption(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(
                                        isSelected ? VeloPalette.primaryText : VeloPalette.secondaryText
                                    )
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.veloTactilePress(scale: 0.96, opacity: 0.94))
                        .id(template)
                        .accessibilityLabel(template.displayName)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
            .onChange(of: selectedTemplate) { _, newTemplate in
                withAnimation(.easeInOut(duration: 0.22)) {
                    proxy.scrollTo(newTemplate, anchor: .center)
                }
            }
        }
    }
}

// MARK: - 极简数据项勾选 Sheet

private struct RideShareMetricsPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let payload: RideSharePosterPayload
    let template: RideSharePosterTemplate
    @Binding var selectedMetrics: [RideShareMetricKind]

    private var effectiveMetrics: [RideShareMetricKind] {
        RideSharePosterConfiguration.effectiveSelectedMetrics(
            from: selectedMetrics,
            availableMetrics: payload.availableMetrics,
            maxCount: template.maxDisplayedMetrics
        )
    }

    private var templateDefaultMetrics: [RideShareMetricKind] {
        RideSharePosterConfiguration.defaultSelectedMetrics(
            for: payload,
            template: template
        )
    }

    private var isAtMetricCap: Bool {
        effectiveMetrics.count >= template.maxDisplayedMetrics
    }

    var body: some View {
        let currentEffective = effectiveMetrics
        let defaults = templateDefaultMetrics

        VStack(spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("展示数据")
                        .font(VeloTypography.sectionTitle(size: 17))
                        .foregroundStyle(VeloPalette.primaryText)

                    Text(
                        isAtMetricCap
                            ? "已选 \(currentEffective.count) / \(template.maxDisplayedMetrics) · 取消一项后可替换"
                            : "已选 \(currentEffective.count) / \(template.maxDisplayedMetrics)"
                    )
                    .font(VeloTypography.caption(size: 12, weight: .regular))
                    .foregroundStyle(VeloPalette.secondaryText)
                }

                Spacer(minLength: 12)

                if currentEffective != defaults {
                    Button("恢复默认") {
                        HapticFeedback.light()
                        selectedMetrics = defaults
                    }
                    .font(VeloTypography.body(size: 13.5, weight: .medium))
                    .foregroundStyle(VeloPalette.secondaryText)
                    .buttonStyle(.plain)
                    .padding(.trailing, 8)
                }

                Button("完成") {
                    dismiss()
                }
                .font(VeloTypography.body(size: 15, weight: .semibold))
                .foregroundStyle(VeloPalette.athleticBlue)
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 14)

            HairlineDivider(axis: .horizontal)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(Array(payload.availableMetrics.enumerated()), id: \.element.id) { index, kind in
                        if index > 0 {
                            HairlineDivider(axis: .horizontal)
                                .padding(.leading, 16)
                        }

                        metricRow(for: kind, effectiveMetrics: currentEffective)
                    }
                }
                .veloCardChrome(cornerRadius: 16)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            }
        }
        .background(VeloPalette.canvasBackground.ignoresSafeArea())
    }

    private func metricRow(
        for kind: RideShareMetricKind,
        effectiveMetrics: [RideShareMetricKind]
    ) -> some View {
        let isSelected = effectiveMetrics.contains(kind)
        let isLastRemaining = isSelected && effectiveMetrics.count <= 1
        let isBlockedByCap = !isSelected && effectiveMetrics.count >= template.maxDisplayedMetrics

        return Button {
            guard !isBlockedByCap else { return }
            var draft = RideSharePosterConfiguration(
                template: template,
                selectedMetrics: effectiveMetrics
            )
            let changed = draft.toggleMetric(
                kind,
                availableMetrics: payload.availableMetrics,
                maxCount: template.maxDisplayedMetrics
            )
            if changed {
                HapticFeedback.selection()
                selectedMetrics = draft.selectedMetrics
            } else {
                HapticFeedback.light()
            }
        } label: {
            HStack(spacing: 12) {
                Text(kind.displayName)
                    .font(VeloTypography.body(size: 15, weight: .medium))
                    .foregroundStyle(isBlockedByCap ? VeloPalette.secondaryText.opacity(0.55) : VeloPalette.primaryText)

                Spacer(minLength: 8)

                Text(formattedPickerValue(for: kind))
                    .font(VeloTypography.body(size: 15, weight: .semibold))
                    .foregroundStyle(isBlockedByCap ? VeloPalette.secondaryText.opacity(0.45) : VeloPalette.secondaryText)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(
                        isSelected
                            ? VeloPalette.athleticBlue
                            : VeloPalette.secondaryText.opacity(isBlockedByCap ? 0.20 : 0.35)
                    )
                    .opacity(isLastRemaining ? 0.55 : 1.0)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBlockedByCap)
        .accessibilityLabel("\(kind.displayName)，\(formattedPickerValue(for: kind))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func formattedPickerValue(for kind: RideShareMetricKind) -> String {
        guard let item = payload.metricItem(for: kind) else { return "--" }
        switch kind {
        case .averageHeartRate:
            return "\(item.value) bpm"
        case .averageCadence:
            return "\(item.value) RPM"
        default:
            return item.formattedInline
        }
    }
}

// MARK: - 共享胶囊样式修饰器与 PhotosPicker 标签视图

private struct RideShareCapsuleChromeModifier: ViewModifier {
    let horizontalPadding: CGFloat
    let minWidth: CGFloat?
    let height: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, horizontalPadding)
            .frame(minWidth: minWidth, minHeight: height)
            .background(VeloPalette.cardSurface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(VeloPalette.hairline, lineWidth: 0.5)
            }
    }
}

private extension View {
    func rideShareCapsuleChrome(
        horizontalPadding: CGFloat,
        minWidth: CGFloat? = nil,
        height: CGFloat
    ) -> some View {
        modifier(
            RideShareCapsuleChromeModifier(
                horizontalPadding: horizontalPadding,
                minWidth: minWidth,
                height: height
            )
        )
    }
}

private struct RideShareEmptyPhotoPromptLabelView: View {
    let isLoading: Bool

    var body: some View {
        HStack(spacing: 7) {
            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.white)
            } else {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
            }
            Text(isLoading ? "载入照片中" : "轻点选择照片")
                .font(VeloTypography.body(size: 13.5, weight: .medium))
        }
        .foregroundStyle(Color.white.opacity(0.92))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.46), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
        }
    }
}

private struct RideSharePhotoPickerLabelView: View {
    let isLoading: Bool
    let hasSelectedPhoto: Bool

    var body: some View {
        HStack(spacing: 6) {
            if isLoading {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 13, weight: .semibold))
            }
            Text(hasSelectedPhoto ? "换照片" : "选照片")
                .font(VeloTypography.body(size: 13, weight: .medium))
        }
        .foregroundStyle(VeloPalette.primaryText)
        .rideShareCapsuleChrome(horizontalPadding: 13, height: 36)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}

//
//  RideSharePosterViews.swift
//  VeloPro
//
//  骑行海报工坊 7 套固定基准尺寸海报视图（4:5 400×500，9:16 360×640，ImageRenderer @3x 导出）。
//

import CoreGraphics
import SwiftUI
import UIKit

// MARK: - 固定静态海报材质色板（脱离系统深浅模式动态漂移，保证 ImageRenderer 导出 100% 稳定）

private enum PosterPalette {
    static let paperCanvas = Color.white
    static let coolPaperCanvas = Color(red: 245.0 / 255.0, green: 246.0 / 255.0, blue: 248.0 / 255.0)
    static let carbonCanvas = Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0)
    static let graphiteCard = Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 28.0 / 255.0)
    static let trackSlashFill = Color(red: 26.0 / 255.0, green: 26.0 / 255.0, blue: 30.0 / 255.0)
    static let darkroomGlow = Color(red: 34.0 / 255.0, green: 34.0 / 255.0, blue: 40.0 / 255.0)
    static let inkPrimary = Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0)
    static let inkSecondary = Color(red: 110.0 / 255.0, green: 110.0 / 255.0, blue: 115.0 / 255.0)
    static let lightPrimary = Color.white
    static let lightSecondary = Color(red: 152.0 / 255.0, green: 152.0 / 255.0, blue: 159.0 / 255.0)
    static let appleBlueLight = Color(red: 0.0, green: 122.0 / 255.0, blue: 1.0)
    static let appleBlueDark = Color(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0)

    static func surfaceBackground(for tone: RideShareSurfaceTone) -> Color {
        switch tone {
        case .paperLight: paperCanvas
        case .carbonDark: carbonCanvas
        }
    }

    static func primaryText(for tone: RideShareSurfaceTone) -> Color {
        switch tone {
        case .paperLight: inkPrimary
        case .carbonDark: lightPrimary
        }
    }

    static func secondaryText(for tone: RideShareSurfaceTone) -> Color {
        switch tone {
        case .paperLight: inkSecondary
        case .carbonDark: lightSecondary
        }
    }

    static func hairline(for tone: RideShareSurfaceTone) -> Color {
        switch tone {
        case .paperLight: Color.black.opacity(0.11)
        case .carbonDark: Color.white.opacity(0.14)
        }
    }

    static func routeAccentEndColor(for tone: RideShareSurfaceTone) -> Color {
        switch tone {
        case .paperLight: appleBlueLight
        case .carbonDark: appleBlueDark
        }
    }

    static func elevationFill(for tone: RideShareSurfaceTone) -> Color {
        switch tone {
        case .paperLight: inkPrimary.opacity(0.07)
        case .carbonDark: Color.white.opacity(0.10)
        }
    }

    static func elevationStroke(for tone: RideShareSurfaceTone) -> Color {
        switch tone {
        case .paperLight: inkPrimary.opacity(0.30)
        case .carbonDark: Color.white.opacity(0.36)
        }
    }
}

// MARK: - 统一海报画布入口（基准逻辑尺寸，直接供预览与 ImageRenderer 共享）

/// 统一骑行海报逻辑基准画布视图（严格按 `400×500` 或 `360×640` 布局）。
struct RideSharePosterCanvasView: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let mapImage: UIImage?
    let userPhoto: UIImage?

    init(
        payload: RideSharePosterPayload,
        configuration: RideSharePosterConfiguration,
        mapImage: UIImage? = nil,
        userPhoto: UIImage? = nil
    ) {
        self.payload = payload
        self.configuration = configuration
        self.mapImage = mapImage
        self.userPhoto = userPhoto
    }

    var body: some View {
        let canvasSize = configuration.aspectRatio.canvasSize

        Group {
            switch configuration.template {
            case .satelliteEditorial:
                SatelliteEditorialPosterView(
                    payload: payload,
                    configuration: configuration,
                    mapImage: mapImage,
                    canvasSize: canvasSize
                )
            case .midnightMinimalMap:
                RoadNetworkMinimalMapPosterView(
                    payload: payload,
                    configuration: configuration,
                    mapImage: mapImage,
                    canvasSize: canvasSize,
                    isLight: false
                )
            case .whiteMinimalMap:
                RoadNetworkMinimalMapPosterView(
                    payload: payload,
                    configuration: configuration,
                    mapImage: mapImage,
                    canvasSize: canvasSize,
                    isLight: true
                )
            case .paperPrint:
                PaperPrintPosterView(
                    payload: payload,
                    configuration: configuration,
                    canvasSize: canvasSize
                )
            case .trackPoster:
                TrackPosterView(
                    payload: payload,
                    configuration: configuration,
                    mapImage: mapImage,
                    canvasSize: canvasSize
                )
            case .editorialReceipt:
                EditorialReceiptPosterView(
                    payload: payload,
                    configuration: configuration,
                    canvasSize: canvasSize
                )
            case .photoStory:
                PhotoStoryPosterView(
                    payload: payload,
                    configuration: configuration,
                    userPhoto: userPhoto,
                    canvasSize: canvasSize
                )
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .clipped()
    }
}

/// 等比缩放预览容器：将固定基准画布无损缩放至任意预览尺寸，保证预览与 `@3x` 导出零排版偏差。
struct RideSharePosterScaledPreview: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let mapImage: UIImage?
    let userPhoto: UIImage?

    init(
        payload: RideSharePosterPayload,
        configuration: RideSharePosterConfiguration,
        mapImage: UIImage? = nil,
        userPhoto: UIImage? = nil
    ) {
        self.payload = payload
        self.configuration = configuration
        self.mapImage = mapImage
        self.userPhoto = userPhoto
    }

    var body: some View {
        let baseSize = configuration.aspectRatio.canvasSize

        GeometryReader { proxy in
            let scale = min(
                proxy.size.width / max(baseSize.width, 1),
                proxy.size.height / max(baseSize.height, 1)
            )
            RideSharePosterCanvasView(
                payload: payload,
                configuration: configuration,
                mapImage: mapImage,
                userPhoto: userPhoto
            )
            .scaleEffect(scale)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .aspectRatio(configuration.aspectRatio.widthToHeightRatio, contentMode: .fit)
    }
}

// MARK: - 模板 1：航拍大片（.satelliteEditorial）

private struct SatelliteEditorialPosterView: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let mapImage: UIImage?
    let canvasSize: CGSize

    private var isStory: Bool {
        configuration.aspectRatio == .story9x16
    }

    var body: some View {
        let metrics = configuration.resolvedMetrics(for: payload, limit: RideSharePosterTemplate.satelliteEditorial.maxDisplayedMetrics)
        let horizontalPadding: CGFloat = isStory ? 22 : 24

        ZStack {
            // 1. 全出血无文字纯卫星底图（离线或无轨迹时降级为碳黑精密矢量轨迹底）
            PosterMapOrFallbackBackdrop(
                mapImage: mapImage,
                canvasSize: canvasSize,
                geometry: payload.routeGeometry,
                fallbackRouteInsets: EdgeInsets(
                    top: isStory ? 96 : 68,
                    leading: 34,
                    bottom: isStory ? 224 : 176,
                    trailing: 34
                )
            )

            // 2. 顶部轻压暗 + 底部丝滑杂志暗角蒙版
            PosterVignetteOverlay(
                canvasSize: canvasSize,
                topColor: .black,
                topOpacity: 0.42,
                topHeightRatio: 0.18,
                bottomColor: .black,
                bottomMidOpacity: 0.48,
                bottomMidLocation: 0.42,
                bottomEndOpacity: 0.86,
                bottomHeightRatio: isStory ? 0.44 : 0.48
            )

            // 3. 排版层：右上极简字标 + 左下标题/区县日期 + 三列凝缩大数字
            VStack(alignment: .leading, spacing: 0) {
                PosterHeaderRow(
                    showsWatermark: configuration.showsWatermark,
                    watermarkColor: Color.white.opacity(0.94),
                    accentDot: true
                ) {
                    HStack(spacing: 6) {
                        Rectangle()
                            .fill(Color.white.opacity(0.88))
                            .frame(width: 2.5, height: 11)
                        PosterMetaLineText(
                            text: payload.dateText,
                            size: 10.5,
                            weight: .semibold,
                            tracking: 1.0,
                            color: Color.white.opacity(0.84),
                            minimumScaleFactor: 1.0
                        )
                    }
                }
                .padding(.top, isStory ? 30 : 22)
                .padding(.horizontal, horizontalPadding)

                Spacer(minLength: 0)

                VStack(alignment: .leading, spacing: isStory ? 12 : 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        PosterTitleText(
                            text: payload.title,
                            size: isStory ? 24 : 25,
                            color: PosterPalette.lightPrimary,
                            minimumScaleFactor: 0.68
                        )

                        PosterMetaLineText(
                            text: payload.metaLine,
                            size: 11.5,
                            weight: .medium,
                            tracking: 0,
                            color: Color.white.opacity(0.76),
                            minimumScaleFactor: 0.82
                        )
                    }

                    PosterHorizontalRule(color: Color.white.opacity(0.18))

                    PosterMetricsRow(
                        metrics: metrics,
                        valueSize: isStory ? 25 : 27,
                        unitSize: 11.5,
                        labelSize: 9.5,
                        valueColor: PosterPalette.lightPrimary,
                        unitColor: Color.white.opacity(0.68),
                        labelColor: Color.white.opacity(0.62)
                    )
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.bottom, isStory ? 34 : 24)
            }
        }
    }
}

// MARK: - 模板 2 & 3：午夜路网（.midnightMinimalMap）与白色路网（.whiteMinimalMap）黑白双生

private struct RoadNetworkMinimalMapPosterView: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let mapImage: UIImage?
    let canvasSize: CGSize
    let isLight: Bool

    private var isStory: Bool {
        configuration.aspectRatio == .story9x16
    }

    var body: some View {
        let metrics = configuration.resolvedMetrics(
            for: payload,
            limit: configuration.template.maxDisplayedMetrics
        )
        let horizontalPadding: CGFloat = isStory ? 20 : 22
        let vignetteColor = isLight ? PosterPalette.paperCanvas : PosterPalette.carbonCanvas
        let primaryColor = isLight ? PosterPalette.inkPrimary : PosterPalette.lightPrimary
        let secondaryColor = isLight ? PosterPalette.inkSecondary : PosterPalette.lightSecondary
        let ruleColor = isLight ? Color.black.opacity(0.12) : Color.white.opacity(0.16)
        let verticalRuleColor = isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.12)

        ZStack {
            PosterMapOrFallbackBackdrop(
                mapImage: mapImage,
                canvasSize: canvasSize,
                geometry: payload.routeGeometry,
                fallbackRouteInsets: EdgeInsets(
                    top: isStory ? 114 : 88,
                    leading: 32,
                    bottom: isStory ? 176 : 138,
                    trailing: 32
                ),
                isLight: isLight
            )

            PosterVignetteOverlay(
                canvasSize: canvasSize,
                topColor: vignetteColor,
                topOpacity: isLight ? 0.88 : 0.82,
                topHeightRatio: 0.24,
                bottomColor: vignetteColor,
                bottomMidOpacity: isLight ? 0.90 : 0.84,
                bottomMidLocation: 0.45,
                bottomEndOpacity: isLight ? 0.98 : 0.96,
                bottomHeightRatio: isStory ? 0.30 : 0.34
            )

            VStack(alignment: .leading, spacing: 0) {
                // 顶部极简标题与日期字标
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        PosterMetaLineText(
                            text: payload.metaLine,
                            size: 10.5,
                            weight: .medium,
                            tracking: 0,
                            color: secondaryColor,
                            minimumScaleFactor: 0.82
                        )

                        PosterTitleText(
                            text: payload.title,
                            size: isStory ? 18 : 19,
                            color: primaryColor,
                            minimumScaleFactor: 0.72
                        )
                    }

                    Spacer(minLength: 8)

                    if configuration.showsWatermark {
                        PosterBrandWordmark(color: primaryColor, accentDot: true)
                            .padding(.top, 2)
                    }
                }
                .padding(.top, isStory ? 30 : 22)
                .padding(.horizontal, horizontalPadding)

                Spacer(minLength: 0)

                // 底部四项紧凑等宽指标条
                VStack(spacing: isStory ? 12 : 10) {
                    PosterHorizontalRule(color: ruleColor)

                    PosterMetricsRow(
                        metrics: metrics,
                        useCompactLabel: true,
                        showsVerticalDividers: true,
                        verticalDividerColor: verticalRuleColor,
                        valueSize: isStory ? 20 : 22,
                        unitSize: 10,
                        labelSize: 9,
                        valueColor: primaryColor,
                        unitColor: secondaryColor,
                        labelColor: secondaryColor
                    )
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.bottom, isStory ? 32 : 22)
            }
        }
    }
}

// MARK: - 模板 3：纸白藏书票（.paperPrint）

private struct PaperPrintPosterView: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let canvasSize: CGSize

    private var tone: RideShareSurfaceTone {
        configuration.surfaceTone
    }

    private var isStory: Bool {
        configuration.aspectRatio == .story9x16
    }

    var body: some View {
        let metrics = configuration.resolvedMetrics(for: payload, limit: RideSharePosterTemplate.paperPrint.maxDisplayedMetrics)
        let primary = PosterPalette.primaryText(for: tone)
        let secondary = PosterPalette.secondaryText(for: tone)
        let hairline = PosterPalette.hairline(for: tone)
        let outerPadding: CGFloat = isStory ? 24 : 26
        let hasRoute = payload.routeGeometry.hasDrawablePath || payload.routeGeometry.isSinglePoint

        ZStack {
            PosterPalette.surfaceBackground(for: tone)

            VStack(alignment: .leading, spacing: 0) {
                // 顶部杂志页眉
                PosterHeaderRow(
                    showsWatermark: configuration.showsWatermark,
                    watermarkColor: primary,
                    accentDot: true
                ) {
                    PosterMetaLineText(
                        text: payload.metaLine,
                        size: 10,
                        weight: .medium,
                        tracking: 0,
                        color: secondary,
                        minimumScaleFactor: 0.8
                    )
                }

                PosterHorizontalRule(color: hairline)
                    .padding(.top, 10)
                    .padding(.bottom, isStory ? 14 : 11)

                // 骑行主标题
                PosterTitleText(
                    text: payload.title,
                    size: hasRoute ? (isStory ? 22 : 21) : (isStory ? 30 : 28),
                    color: primary,
                    minimumScaleFactor: 0.70
                )

                if hasRoute {
                    // 超大留白锐利矢量轨迹（完全零地图干扰）
                    PosterVectorRouteView(
                        geometry: payload.routeGeometry,
                        lineWidth: isStory ? 3.5 : 3.3,
                        strokeColor: primary,
                        casingColor: nil,
                        startFillColor: secondary,
                        endFillColor: PosterPalette.routeAccentEndColor(for: tone),
                        ringColor: PosterPalette.surfaceBackground(for: tone)
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: isStory ? 268 : 196)
                    .padding(.vertical, isStory ? 18 : 12)
                } else {
                    Spacer(minLength: isStory ? 28 : 20)
                }

                // 精致低饱和海拔剖面剪影（无轨迹且无有效海拔时一并收起避免空盒）
                if hasRoute || payload.elevationProfile.isDrawable {
                    VStack(alignment: .leading, spacing: 5) {
                        PosterElevationSilhouetteView(
                            profile: payload.elevationProfile,
                            fillColor: PosterPalette.elevationFill(for: tone),
                            strokeColor: PosterPalette.elevationStroke(for: tone)
                        )
                        .frame(height: isStory ? 44 : 36)

                        HStack {
                            Text("海拔剖面")
                                .font(VeloTypography.caption(size: 9, weight: .medium))
                                .foregroundStyle(secondary)

                            Spacer(minLength: 8)

                            Text("爬升 \(Int(payload.elevationGainMeters.rounded())) m")
                                .font(VeloTypography.caption(size: 9.5, weight: .semibold))
                                .foregroundStyle(secondary)
                        }
                    }
                    .padding(.bottom, isStory ? 18 : 14)
                }

                PosterHorizontalRule(color: hairline)
                    .padding(.bottom, isStory ? 16 : 12)

                // 底部三列杂志大号核心数字
                PosterMetricsRow(
                    metrics: metrics,
                    valueSize: isStory ? 26 : 27,
                    unitSize: 11.5,
                    labelSize: 9.5,
                    valueColor: primary,
                    unitColor: secondary,
                    labelColor: secondary
                )

                Spacer(minLength: hasRoute ? 0 : 18)

                // 极简底部版权与时间归档行
                HStack {
                    Text("\(payload.dateText) · \(payload.timeText)")
                        .font(VeloTypography.caption(size: 9.5, weight: .medium))
                        .tracking(0.6)
                        .foregroundStyle(secondary.opacity(0.82))

                    Spacer(minLength: 8)

                    Text(payload.archivalTag)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(secondary.opacity(0.76))
                }
            }
            .padding(.horizontal, outerPadding)
            .padding(.top, isStory ? 30 : 24)
            .padding(.bottom, isStory ? 28 : 20)
        }
    }
}

// MARK: - 模板 5：几何赛道（.trackPoster）

private struct TrackPosterView: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let mapImage: UIImage?
    let canvasSize: CGSize

    private var isStory: Bool {
        configuration.aspectRatio == .story9x16
    }

    var body: some View {
        let metrics = configuration.resolvedMetrics(for: payload, limit: RideSharePosterTemplate.trackPoster.maxDisplayedMetrics)
        let cardLayout = RideSharePosterTemplate.trackCardLayoutMetrics(for: configuration.aspectRatio)
        let horizontalPadding = cardLayout.horizontalPadding
        let cardHeight = cardLayout.cardHeight
        let hasRoute = payload.routeGeometry.hasDrawablePath || payload.routeGeometry.isSinglePoint
        let showsMapCard = mapImage != nil || hasRoute

        ZStack {
            // 1. 哑光碳黑质感底
            PosterPalette.carbonCanvas

            // 2. 建筑级深石墨几何斜切平面（零模糊、零发光、纯黑白灰阶）
            TrackDiagonalSlashShape()
                .fill(PosterPalette.trackSlashFill)
                .overlay {
                    TrackDiagonalSlashShape()
                        .stroke(Color.white.opacity(0.08), lineWidth: 0.75)
                }
                .frame(width: canvasSize.width, height: canvasSize.height)

            VStack(alignment: .leading, spacing: 0) {
                // 顶栏
                PosterHeaderRow(
                    showsWatermark: configuration.showsWatermark,
                    watermarkColor: PosterPalette.lightPrimary,
                    accentDot: false
                ) {
                    PosterMetaLineText(
                        text: payload.metaLine,
                        size: 10.5,
                        weight: .semibold,
                        tracking: 0,
                        color: PosterPalette.lightPrimary.opacity(0.82),
                        minimumScaleFactor: 0.80
                    )
                }
                .padding(.top, isStory ? 30 : 22)

                Spacer(minLength: isStory ? 20 : 14)

                if showsMapCard {
                    // 居中大圆角无字地图卡（无地图时优雅展示深石墨矢量轨迹卡）
                    let cardWidth = canvasSize.width - horizontalPadding * 2
                    ZStack {
                        if let mapImage {
                            PosterFullBleedImageView(
                                image: mapImage,
                                targetSize: CGSize(width: cardWidth, height: cardHeight)
                            )
                        } else {
                            ZStack {
                                PosterPalette.graphiteCard
                                PosterSubtleTechnicalGrid()
                                    .stroke(Color.white.opacity(0.05), lineWidth: 0.5)
                                PosterVectorRouteView(
                                    geometry: payload.routeGeometry,
                                    lineWidth: 3.4,
                                    strokeColor: PosterPalette.lightPrimary,
                                    casingColor: PosterPalette.carbonCanvas.opacity(0.75),
                                    startFillColor: PosterPalette.lightSecondary,
                                    endFillColor: PosterPalette.appleBlueDark,
                                    ringColor: PosterPalette.graphiteCard
                                )
                                .padding(24)
                            }
                            .frame(width: cardWidth, height: cardHeight)
                        }
                    }
                    .frame(width: cardWidth, height: cardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                    }

                    Spacer(minLength: isStory ? 24 : 16)
                } else {
                    Spacer(minLength: isStory ? 36 : 24)
                }

                // 下方标题与核心三列数据
                VStack(alignment: .leading, spacing: isStory ? 12 : 10) {
                    HStack(alignment: .center, spacing: 8) {
                        Rectangle()
                            .fill(PosterPalette.lightPrimary)
                            .frame(width: showsMapCard ? 24 : 36, height: 2.5)
                        Text(payload.timeText)
                            .font(VeloTypography.caption(size: 10.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(PosterPalette.lightSecondary)
                    }

                    PosterTitleText(
                        text: payload.title,
                        size: showsMapCard ? (isStory ? 23 : 22) : (isStory ? 32 : 30),
                        color: PosterPalette.lightPrimary,
                        minimumScaleFactor: 0.70
                    )

                    PosterHorizontalRule(color: Color.white.opacity(0.12))

                    PosterMetricsRow(
                        metrics: metrics,
                        valueSize: showsMapCard ? (isStory ? 25 : 26) : (isStory ? 30 : 31),
                        unitSize: 11,
                        labelSize: 9.5,
                        valueColor: PosterPalette.lightPrimary,
                        unitColor: PosterPalette.lightSecondary,
                        labelColor: PosterPalette.lightSecondary
                    )
                }
                .padding(.bottom, isStory ? 34 : 24)
            }
            .padding(.horizontal, horizontalPadding)
        }
    }
}

// MARK: - 模板 5：骑行小票（.editorialReceipt）

private struct EditorialReceiptPosterView: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let canvasSize: CGSize

    private var tone: RideShareSurfaceTone {
        configuration.surfaceTone
    }

    private var isStory: Bool {
        configuration.aspectRatio == .story9x16
    }

    var body: some View {
        let metrics = configuration.resolvedMetrics(for: payload, limit: RideSharePosterTemplate.editorialReceipt.maxDisplayedMetrics)
        let primary = PosterPalette.primaryText(for: tone)
        let secondary = PosterPalette.secondaryText(for: tone)
        let hairline = PosterPalette.hairline(for: tone)
        let outerPadding: CGFloat = isStory ? 26 : 28
        let hasRoute = payload.routeGeometry.hasDrawablePath || payload.routeGeometry.isSinglePoint

        ZStack {
            PosterPalette.surfaceBackground(for: tone)

            VStack(alignment: .leading, spacing: 0) {
                // 小票报头
                HStack(alignment: .firstTextBaseline) {
                    if configuration.showsWatermark {
                        PosterBrandWordmark(color: primary, accentDot: true)
                    } else {
                        Text("骑行记录")
                            .font(VeloTypography.caption(size: 11, weight: .semibold))
                            .foregroundStyle(primary)
                    }

                    Spacer(minLength: 8)

                    Text(payload.archivalTag)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(secondary)
                }

                // 复古双细线
                VStack(spacing: 2) {
                    Rectangle().fill(primary.opacity(0.32)).frame(height: 0.75)
                    Rectangle().fill(hairline).frame(height: 0.5)
                }
                .padding(.top, 9)
                .padding(.bottom, isStory ? 16 : 12)

                // 标题与日期地名
                VStack(alignment: .leading, spacing: 4) {
                    PosterTitleText(
                        text: payload.title,
                        size: isStory ? 19 : 18,
                        color: primary,
                        minimumScaleFactor: 0.72
                    )

                    PosterMetaLineText(
                        text: payload.metaLine,
                        size: 10.5,
                        weight: .medium,
                        tracking: 0,
                        color: secondary,
                        minimumScaleFactor: 0.82
                    )
                }

                if hasRoute {
                    // 居中高反差矢量路线印记
                    PosterVectorRouteView(
                        geometry: payload.routeGeometry,
                        lineWidth: 2.9,
                        strokeColor: primary,
                        casingColor: nil,
                        startFillColor: secondary,
                        endFillColor: PosterPalette.routeAccentEndColor(for: tone),
                        ringColor: PosterPalette.surfaceBackground(for: tone)
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: isStory ? 174 : 114)
                    .padding(.vertical, isStory ? 20 : 12)
                } else {
                    Spacer(minLength: isStory ? 22 : 16)
                        .frame(maxHeight: isStory ? 34 : 22)
                }

                PosterDottedDivider(color: secondary.opacity(0.42), lineWidth: 0.9, dashGap: 3.6)
                    .padding(.bottom, isStory ? 18 : 12)

                // 复古等宽点状引导线指标清单（最多 6 项）
                VStack(spacing: hasRoute ? (isStory ? 14 : 10) : (isStory ? 18 : 14)) {
                    ForEach(metrics) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(item.label)
                                .font(VeloTypography.metricLabel(size: isStory ? 12.5 : 12, weight: .medium))
                                .foregroundStyle(secondary)
                                .fixedSize(horizontal: true, vertical: false)

                            PosterDottedDivider(color: secondary.opacity(0.35), lineWidth: 1.0, dashGap: 4.0)
                                .alignmentGuide(.firstTextBaseline) { d in d[.bottom] + 2 }

                            Text(item.formattedInline)
                                .font(VeloTypography.custom(size: isStory ? 16 : 15, weight: .semibold))
                                .foregroundStyle(primary)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }

                Spacer(minLength: 12)

                // 小票底栏
                PosterDottedDivider(color: secondary.opacity(0.42), lineWidth: 0.9, dashGap: 3.6)
                    .padding(.bottom, 10)

                HStack(alignment: .center) {
                    Text("\(payload.dateText) \(payload.timeText)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .tracking(0.4)
                        .foregroundStyle(secondary)

                    Spacer(minLength: 8)

                    if configuration.showsWatermark {
                        Text("VELOPRO")
                            .font(VeloTypography.custom(size: 10, weight: .bold))
                            .tracking(2.2)
                            .foregroundStyle(primary.opacity(0.75))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .padding(.horizontal, outerPadding)
            .padding(.top, isStory ? 32 : 24)
            .padding(.bottom, isStory ? 30 : 22)
        }
    }
}

// MARK: - 模板 6：照片封面（.photoStory）

private struct PhotoStoryPosterView: View {
    let payload: RideSharePosterPayload
    let configuration: RideSharePosterConfiguration
    let userPhoto: UIImage?
    let canvasSize: CGSize

    private var isStory: Bool {
        configuration.aspectRatio == .story9x16
    }

    var body: some View {
        let metrics = configuration.resolvedMetrics(for: payload, limit: RideSharePosterTemplate.photoStory.maxDisplayedMetrics)
        let horizontalPadding: CGFloat = isStory ? 22 : 24

        ZStack {
            // 1. 实拍骑行照（未选图时优雅回落深邃哑光碳黑暗房底）
            if let userPhoto {
                PosterFullBleedImageView(
                    image: userPhoto,
                    targetSize: canvasSize,
                    scale: configuration.clampedPhotoScale,
                    offset: configuration.safePhotoOffset
                )
            } else {
                ZStack {
                    PosterPalette.carbonCanvas
                    RadialGradient(
                        colors: [
                            PosterPalette.darkroomGlow.opacity(0.85),
                            PosterPalette.carbonCanvas,
                        ],
                        center: UnitPoint(x: 0.5, y: 0.34),
                        startRadius: 12,
                        endRadius: canvasSize.height * 0.62
                    )
                    PosterSubtleTechnicalGrid()
                        .stroke(Color.white.opacity(0.035), lineWidth: 0.5)
                }
            }

            // 2. 上轻下重电影感暗角蒙版
            PosterVignetteOverlay(
                canvasSize: canvasSize,
                topColor: .black,
                topOpacity: 0.45,
                topHeightRatio: 0.18,
                bottomColor: .black,
                bottomMidOpacity: 0.48,
                bottomMidLocation: 0.42,
                bottomEndOpacity: 0.88,
                bottomHeightRatio: isStory ? 0.44 : 0.48
            )

            // 3. 排版层：顶部极简日期与字标 + 底部左侧大数字 / 右侧悬浮精巧纯白轨迹
            VStack(alignment: .leading, spacing: 0) {
                PosterHeaderRow(
                    showsWatermark: configuration.showsWatermark,
                    watermarkColor: Color.white.opacity(0.94),
                    accentDot: true
                ) {
                    PosterMetaLineText(
                        text: payload.metaLine,
                        size: 10.5,
                        weight: .semibold,
                        tracking: 0,
                        color: Color.white.opacity(0.84),
                        minimumScaleFactor: 0.80
                    )
                }
                .padding(.top, isStory ? 30 : 22)
                .padding(.horizontal, horizontalPadding)

                Spacer(minLength: 0)

                HStack(alignment: .bottom, spacing: 14) {
                    // 左侧标题与三项凝缩大数字
                    VStack(alignment: .leading, spacing: isStory ? 12 : 10) {
                        PosterTitleText(
                            text: payload.title,
                            size: isStory ? 22 : 21,
                            color: PosterPalette.lightPrimary,
                            minimumScaleFactor: 0.70
                        )

                        PosterMetricsRow(
                            metrics: metrics,
                            useCompactLabel: true,
                            expandsColumns: false,
                            valueSize: isStory ? 23 : 24,
                            unitSize: 10.5,
                            labelSize: 9,
                            valueColor: PosterPalette.lightPrimary,
                            unitColor: Color.white.opacity(0.70),
                            labelColor: Color.white.opacity(0.62)
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // 右侧悬浮精巧纯白轨迹（零底框，直接悬浮在暗角之上）
                    if payload.routeGeometry.hasDrawablePath {
                        PosterVectorRouteView(
                            geometry: payload.routeGeometry,
                            lineWidth: 2.6,
                            strokeColor: PosterPalette.lightPrimary,
                            casingColor: Color.black.opacity(0.55),
                            startFillColor: Color(red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 30.0 / 255.0),
                            endFillColor: PosterPalette.appleBlueDark,
                            ringColor: Color.white,
                            showsEndpoints: true
                        )
                        .frame(width: isStory ? 80 : 86, height: isStory ? 80 : 86)
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.bottom, isStory ? 34 : 24)
            }
        }
    }
}

// MARK: - 共享海报骨架与视觉构件（背景裁剪、暗角蒙版、页眉/标题/指标栏、纯字母字标与矢量轨迹）

private struct PosterFullBleedImageView: View {
    let image: UIImage
    let targetSize: CGSize
    var scale: CGFloat = 1.0
    var offset: CGSize = .zero

    var body: some View {
        let base = Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: targetSize.width, height: targetSize.height)

        if scale != 1.0 || offset != .zero {
            base
                .scaleEffect(scale)
                .offset(offset)
                .frame(width: targetSize.width, height: targetSize.height)
                .clipped()
        } else {
            base
                .clipped()
        }
    }
}

private struct PosterMapOrFallbackBackdrop: View {
    let mapImage: UIImage?
    let canvasSize: CGSize
    let geometry: RideShareRouteGeometry
    let fallbackRouteInsets: EdgeInsets
    var isLight: Bool = false

    var body: some View {
        if let mapImage {
            PosterFullBleedImageView(image: mapImage, targetSize: canvasSize)
        } else {
            PosterRouteFallbackBackdrop(
                geometry: geometry,
                routeInsets: fallbackRouteInsets,
                isLight: isLight
            )
        }
    }
}

private struct PosterVignetteOverlay: View {
    let canvasSize: CGSize
    let topColor: Color
    let topOpacity: Double
    let topHeightRatio: CGFloat
    let bottomColor: Color
    let bottomMidOpacity: Double
    let bottomMidLocation: Double
    let bottomEndOpacity: Double
    let bottomHeightRatio: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(
                colors: [
                    topColor.opacity(topOpacity),
                    topColor.opacity(0.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: canvasSize.height * topHeightRatio)

            Spacer(minLength: 0)

            LinearGradient(
                stops: [
                    .init(color: bottomColor.opacity(0.0), location: 0.0),
                    .init(color: bottomColor.opacity(bottomMidOpacity), location: bottomMidLocation),
                    .init(color: bottomColor.opacity(bottomEndOpacity), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: canvasSize.height * bottomHeightRatio)
        }
    }
}

private struct PosterHeaderRow<Leading: View>: View {
    let showsWatermark: Bool
    let watermarkColor: Color
    let accentDot: Bool
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        HStack(alignment: .center) {
            leading()

            Spacer(minLength: 8)

            if showsWatermark {
                PosterBrandWordmark(color: watermarkColor, accentDot: accentDot)
            }
        }
    }
}

private struct PosterTitleText: View {
    let text: String
    let size: CGFloat
    let color: Color
    let minimumScaleFactor: CGFloat

    var body: some View {
        Text(text)
            .font(VeloTypography.pageTitle(size: size, weight: .semibold))
            .tracking(-0.2)
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(minimumScaleFactor)
    }
}

private struct PosterMetaLineText: View {
    let text: String
    let size: CGFloat
    let weight: Font.Weight
    let tracking: CGFloat
    let color: Color
    let minimumScaleFactor: CGFloat

    var body: some View {
        Text(text)
            .font(VeloTypography.custom(size: size, weight: VeloFontWeight(swiftUIWeight: weight)))
            .tracking(tracking)
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(minimumScaleFactor)
    }
}

private struct PosterHorizontalRule: View {
    let color: Color

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 0.5)
    }
}

private struct PosterDottedDivider: View {
    let color: Color
    let lineWidth: CGFloat
    let dashGap: CGFloat

    var body: some View {
        PosterDottedLineShape()
            .stroke(
                color,
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, dash: [1.0, dashGap])
            )
            .frame(height: 1)
    }
}

private struct PosterMetricsRow: View {
    let metrics: [RideShareMetricItem]
    var useCompactLabel: Bool = false
    var showsVerticalDividers: Bool = false
    var verticalDividerColor: Color = Color.white.opacity(0.12)
    var expandsColumns: Bool = true
    let valueSize: CGFloat
    let unitSize: CGFloat
    let labelSize: CGFloat
    let valueColor: Color
    let unitColor: Color
    let labelColor: Color

    var body: some View {
        HStack(
            alignment: showsVerticalDividers ? .center : .firstTextBaseline,
            spacing: showsVerticalDividers ? 0 : 12
        ) {
            ForEach(Array(metrics.enumerated()), id: \.element.id) { index, item in
                if showsVerticalDividers && index > 0 {
                    Rectangle()
                        .fill(verticalDividerColor)
                        .frame(width: 0.5, height: 30)
                        .padding(.horizontal, 6)
                }

                let column = PosterMetricColumn(
                    item: item,
                    useCompactLabel: useCompactLabel,
                    valueSize: valueSize,
                    unitSize: unitSize,
                    labelSize: labelSize,
                    valueColor: valueColor,
                    unitColor: unitColor,
                    labelColor: labelColor
                )

                if expandsColumns {
                    column.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    column
                }
            }
        }
    }
}

/// 凝缩大字距纯字母 `VELOPRO` 字标。
private struct PosterBrandWordmark: View {
    let color: Color
    let accentDot: Bool

    var body: some View {
        HStack(spacing: 5) {
            if accentDot {
                Rectangle()
                    .fill(color.opacity(0.9))
                    .frame(width: 4.5, height: 4.5)
            }
            Text("VELOPRO")
                .font(VeloTypography.custom(size: 11.5, weight: .bold))
                .tracking(2.8)
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// 海报单列指标排版：自然紧凑中文标签 + 凝缩等宽大数字与克制单位（统一缩放，避免窄画幅截断单位）。
private struct PosterMetricColumn: View {
    let item: RideShareMetricItem
    var useCompactLabel: Bool = false
    let valueSize: CGFloat
    let unitSize: CGFloat
    let labelSize: CGFloat
    let valueColor: Color
    let unitColor: Color
    let labelColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(useCompactLabel ? item.compactLabel : item.label)
                .font(VeloTypography.metricLabel(size: labelSize, weight: .medium))
                .foregroundStyle(labelColor)
                .lineLimit(1)

            if let unit = item.unit, !unit.isEmpty {
                let valueText = Text(item.value)
                    .font(VeloTypography.custom(size: valueSize, weight: .semibold))
                    .foregroundStyle(valueColor)
                let unitText = Text("\u{2009}\(unit)")
                    .font(VeloTypography.metricUnit(size: unitSize, weight: .medium))
                    .foregroundStyle(unitColor)
                Text("\(valueText)\(unitText)")
                    .lineLimit(1)
                    .minimumScaleFactor(0.58)
            } else {
                Text(item.value)
                    .font(VeloTypography.custom(size: valueSize, weight: .semibold))
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.58)
            }
        }
    }
}

/// 等比居中矢量骑行轨迹视图（严格保持 `cos(lat)` 真实比例，支持无地图回退与纯矢量藏书票）。
private struct PosterVectorRouteView: View {
    let geometry: RideShareRouteGeometry
    let lineWidth: CGFloat
    let strokeColor: Color
    let casingColor: Color?
    let startFillColor: Color
    let endFillColor: Color
    let ringColor: Color
    var showsEndpoints: Bool = true

    var body: some View {
        Canvas { context, size in
            guard size.width > 4, size.height > 4 else { return }

            let inset = max(lineWidth * 1.8, 6.0)
            let drawableRect = CGRect(
                x: inset,
                y: inset,
                width: max(1, size.width - inset * 2),
                height: max(1, size.height - inset * 2)
            )

            if geometry.hasDrawablePath {
                let mapped = mapNormalizedPoints(geometry: geometry, into: drawableRect)
                guard mapped.count >= 2 else { return }

                var path = Path()
                path.move(to: mapped[0])
                for index in 1..<mapped.count {
                    path.addLine(to: mapped[index])
                }

                if let casingColor {
                    context.stroke(
                        path,
                        with: .color(casingColor),
                        style: StrokeStyle(lineWidth: lineWidth + 2.2, lineCap: .round, lineJoin: .round)
                    )
                }

                context.stroke(
                    path,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )

                if showsEndpoints, let first = mapped.first, let last = mapped.last {
                    drawEndpoint(in: &context, at: first, outerRadius: max(3.6, lineWidth * 1.25), innerRadius: max(1.8, lineWidth * 0.62), innerColor: startFillColor)
                    drawEndpoint(in: &context, at: last, outerRadius: max(4.2, lineWidth * 1.4), innerRadius: max(2.3, lineWidth * 0.78), innerColor: endFillColor)
                }
            } else if geometry.isSinglePoint {
                let center = CGPoint(x: drawableRect.midX, y: drawableRect.midY)
                drawEndpoint(in: &context, at: center, outerRadius: 5.5, innerRadius: 3.0, innerColor: endFillColor)
            }
        }
    }

    private func mapNormalizedPoints(
        geometry: RideShareRouteGeometry,
        into rect: CGRect
    ) -> [CGPoint] {
        // 取出几何体在 [0, 1] 内的真实包围盒，再按统一比例铺满 rect，确保宽长/竖长轨迹都饱满且绝不变形
        let normW = max(geometry.normalizedWidth, 1e-6)
        let normH = max(geometry.normalizedHeight, 1e-6)
        let minNormX = (1.0 - geometry.normalizedWidth) * 0.5
        let minNormY = (1.0 - geometry.normalizedHeight) * 0.5

        let uniformScale = min(rect.width / normW, rect.height / normH)
        let fittedWidth = normW * uniformScale
        let fittedHeight = normH * uniformScale
        let originX = rect.minX + (rect.width - fittedWidth) * 0.5
        let originY = rect.minY + (rect.height - fittedHeight) * 0.5

        return geometry.points.map { pt in
            CGPoint(
                x: originX + (pt.x - minNormX) * uniformScale,
                y: originY + (pt.y - minNormY) * uniformScale
            )
        }
    }

    private func drawEndpoint(
        in context: inout GraphicsContext,
        at center: CGPoint,
        outerRadius: CGFloat,
        innerRadius: CGFloat,
        innerColor: Color
    ) {
        let outerRect = CGRect(
            x: center.x - outerRadius,
            y: center.y - outerRadius,
            width: outerRadius * 2,
            height: outerRadius * 2
        )
        let innerRect = CGRect(
            x: center.x - innerRadius,
            y: center.y - innerRadius,
            width: innerRadius * 2,
            height: innerRadius * 2
        )
        context.fill(Path(ellipseIn: outerRect), with: .color(ringColor))
        context.fill(Path(ellipseIn: innerRect), with: .color(innerColor))
    }
}

/// 低饱和杂志海拔剖面剪影视图（用于 `.paperPrint`）。
private struct PosterElevationSilhouetteView: View {
    let profile: RideShareElevationProfile
    let fillColor: Color
    let strokeColor: Color

    var body: some View {
        Canvas { context, size in
            guard size.width > 4, size.height > 4 else { return }

            if profile.isDrawable {
                let mapped: [CGPoint] = profile.points.map { pt in
                    CGPoint(
                        x: pt.x * size.width,
                        y: size.height - pt.y * size.height
                    )
                }

                var ridgePath = Path()
                ridgePath.move(to: mapped[0])
                for index in 1..<mapped.count {
                    ridgePath.addLine(to: mapped[index])
                }

                var areaPath = ridgePath
                if let last = mapped.last, let first = mapped.first {
                    areaPath.addLine(to: CGPoint(x: last.x, y: size.height))
                    areaPath.addLine(to: CGPoint(x: first.x, y: size.height))
                    areaPath.closeSubpath()
                }

                context.fill(areaPath, with: .color(fillColor))
                context.stroke(
                    ridgePath,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round)
                )
            } else {
                // 无海拔数据时绘制一条克制平缓基线
                var baseline = Path()
                let y = size.height * 0.72
                baseline.move(to: CGPoint(x: 0, y: y))
                baseline.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    baseline,
                    with: .color(strokeColor.opacity(0.5)),
                    style: StrokeStyle(lineWidth: 0.9, lineCap: .round)
                )
            }
        }
    }
}

/// 无地图快照或离线状态下的极简精密矢量轨迹兜底背景（支持纯白与碳黑双生模式）。
private struct PosterRouteFallbackBackdrop: View {
    let geometry: RideShareRouteGeometry
    let routeInsets: EdgeInsets
    let isLight: Bool

    var body: some View {
        let canvas = isLight ? PosterPalette.coolPaperCanvas : PosterPalette.carbonCanvas
        let gridColor = isLight ? Color.black.opacity(0.05) : Color.white.opacity(0.045)
        let strokeColor = isLight ? PosterPalette.inkPrimary : PosterPalette.lightPrimary
        let casingColor = isLight ? Color.white.opacity(0.85) : PosterPalette.carbonCanvas.opacity(0.8)
        let startColor = isLight ? PosterPalette.inkSecondary : PosterPalette.lightSecondary
        let endColor = isLight ? PosterPalette.inkPrimary : PosterPalette.appleBlueDark
        let ringColor = isLight ? Color.white : PosterPalette.carbonCanvas

        ZStack {
            canvas
            PosterSubtleTechnicalGrid()
                .stroke(gridColor, lineWidth: 0.5)
            PosterVectorRouteView(
                geometry: geometry,
                lineWidth: 3.4,
                strokeColor: strokeColor,
                casingColor: casingColor,
                startFillColor: startColor,
                endFillColor: endColor,
                ringColor: ringColor
            )
            .padding(routeInsets)
        }
    }
}

/// 极克制测绘坐标细格底纹（仅用于离线无地图回退与无图暗房画布）。
private nonisolated struct PosterSubtleTechnicalGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let step: CGFloat = 44
        var x = step
        while x < rect.width {
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: rect.height))
            x += step
        }
        var y = step
        while y < rect.height {
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: rect.width, y: y))
            y += step
        }
        return path
    }
}

/// `.trackPoster` 几何赛道斜切底平面。
private nonisolated struct TrackDiagonalSlashShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.width * 0.52, y: 0))
        path.addLine(to: CGPoint(x: rect.width, y: 0))
        path.addLine(to: CGPoint(x: rect.width, y: rect.height * 0.34))
        path.addLine(to: CGPoint(x: rect.width * 0.14, y: rect.height * 0.62))
        path.addLine(to: CGPoint(x: 0, y: rect.height * 0.62))
        path.addLine(to: CGPoint(x: 0, y: rect.height * 0.44))
        path.closeSubpath()
        return path
    }
}

/// `.editorialReceipt` 锐利水平点状引导线。
private nonisolated struct PosterDottedLineShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.width, y: rect.midY))
        return path
    }
}

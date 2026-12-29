//
//  RideSharePosterEngine.swift
//  VeloPro
//
//  骑行海报工坊底层纯逻辑引擎（Swift 6.4 严格并发安全，全部 nonisolated + Sendable）：
//  - 定义 7 套实底成品模板（含「午夜路网」与「白色路网」黑白双生）、画布比例（4:5 / 9:16）、画布色调（纯白 / 碳黑）与可配置指标
//  - 实现 cos(meanLatitude) 经度等比投影归一化与最多 360 点平滑抽稀，杜绝轨迹变形与除零
//  - 实现最多 72 点平滑海拔剖面剪影归一化（平缓路况防噪声放大）
//  - 构建隐私脱敏区县地名、日期星期文案与智能默认指标清单
//

import CoreGraphics
import CoreLocation
import Foundation
import ImageIO
import UIKit

/// 骑行海报 7 套成品模板（全部实底直出，零透明棋盘格、零杂乱装饰）。
nonisolated enum RideSharePosterTemplate: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    /// 航拍大片：全幅 100% 无文字纯卫星底图 + 底部渐暗蒙版 + 三列大数字。
    case satelliteEditorial
    /// 午夜路网：关闭全部 POI 的极简暗黑低噪路网 + 纯白轨迹 + 底部四项紧凑指标条。
    case midnightMinimalMap
    /// 白色路网：高调极简白纸银灰路网 + 深墨纯黑轨迹 + 底部四项紧凑指标条（与「午夜路网」黑白双生）。
    case whiteMinimalMap
    /// 纸白藏书票：纯净美术纸画布 + 超大矢量轨迹 + 海拔剖面剪影 + 杂志数据排版。
    case paperPrint
    /// 几何赛道：碳黑质感底 + 建筑级几何斜条 + 居中大圆角无字地图卡。
    case trackPoster
    /// 骑行小票：纯白/碳黑画布 + 轨迹 + 复古等宽点状引导线清单。
    case editorialReceipt
    /// 照片封面：实拍骑行照（未选图时回落碳黑极简画布）+ 底部暗角 + 悬浮小轨迹。
    case photoStory

    var id: String { rawValue }

    /// 模板简洁中文名称。
    var displayName: String {
        switch self {
        case .satelliteEditorial: "航拍大片"
        case .midnightMinimalMap: "午夜路网"
        case .whiteMinimalMap: "白色路网"
        case .paperPrint: "纸白藏书票"
        case .trackPoster: "几何赛道"
        case .editorialReceipt: "骑行小票"
        case .photoStory: "照片封面"
        }
    }

    /// 模板简短风格说明。
    var subtitle: String {
        switch self {
        case .satelliteEditorial: "无文字纯卫星底图"
        case .midnightMinimalMap: "暗黑低噪路网"
        case .whiteMinimalMap: "极简白纸路网"
        case .paperPrint: "纯白矢量与海拔"
        case .trackPoster: "碳黑几何赛道卡片"
        case .editorialReceipt: "等宽点线数据清单"
        case .photoStory: "实拍封面与小轨迹"
        }
    }

    /// 是否支持纯白 / 碳黑画布色调切换。
    var supportsSurfaceTone: Bool {
        switch self {
        case .paperPrint, .editorialReceipt:
            true
        case .satelliteEditorial, .midnightMinimalMap, .whiteMinimalMap, .trackPoster, .photoStory:
            false
        }
    }

    /// 模板默认画布色调。
    var defaultSurfaceTone: RideShareSurfaceTone {
        switch self {
        case .whiteMinimalMap, .paperPrint, .editorialReceipt:
            .paperLight
        case .satelliteEditorial, .midnightMinimalMap, .trackPoster, .photoStory:
            .carbonDark
        }
    }

    /// 是否支持用户实拍照片背景。
    var supportsUserPhoto: Bool {
        self == .photoStory
    }

    /// 模板所需地图快照底图风格（无地图需求的模板返回 `nil`）。
    var requiredMapSnapshotStyle: RideShareMapSnapshotStyle? {
        switch self {
        case .satelliteEditorial, .trackPoster:
            .satelliteNoLabels
        case .midnightMinimalMap:
            .darkRoadNetwork
        case .whiteMinimalMap:
            .lightRoadNetwork
        case .paperPrint, .editorialReceipt, .photoStory:
            nil
        }
    }

    /// 模板对应的地图构图安全边距预设。
    var mapFraming: RideShareMapFraming {
        switch self {
        case .satelliteEditorial:
            .editorialBottomSafe
        case .midnightMinimalMap, .whiteMinimalMap:
            .midnightBottomSafe
        case .trackPoster:
            .centeredCard
        case .paperPrint, .editorialReceipt, .photoStory:
            .centeredCard
        }
    }

    /// 模板在海报中最多展示的指标条数。
    var maxDisplayedMetrics: Int {
        switch self {
        case .satelliteEditorial: 3
        case .midnightMinimalMap, .whiteMinimalMap: 4
        case .paperPrint: 3
        case .trackPoster: 3
        case .editorialReceipt: 6
        case .photoStory: 3
        }
    }

    /// 赛道海报卡布局尺寸（唯一数据源，由地图快照尺寸与 `TrackPosterView` 共用，杜绝双处硬编码偏移）。
    struct TrackCardLayoutMetrics: Sendable, Equatable {
        let horizontalPadding: CGFloat
        let cardHeight: CGFloat
    }

    static func trackCardLayoutMetrics(for aspectRatio: RideShareAspectRatio) -> TrackCardLayoutMetrics {
        TrackCardLayoutMetrics(
            horizontalPadding: aspectRatio == .story9x16 ? 22 : 24,
            cardHeight: aspectRatio == .story9x16 ? 316 : 248
        )
    }

    /// 模板在指定画幅下的地图快照逻辑尺寸（确保居中地图卡片与全出血底图都无裁剪变形）。
    func mapSnapshotSize(for aspectRatio: RideShareAspectRatio) -> CGSize {
        let canvas = aspectRatio.canvasSize
        switch self {
        case .trackPoster:
            let layout = Self.trackCardLayoutMetrics(for: aspectRatio)
            return CGSize(
                width: max(40, canvas.width - layout.horizontalPadding * 2),
                height: layout.cardHeight
            )
        case .satelliteEditorial, .midnightMinimalMap, .whiteMinimalMap, .paperPrint, .editorialReceipt, .photoStory:
            return canvas
        }
    }
}

/// 骑行海报画布比例（固定逻辑基准画布，配合 `@3x` 实现预览与导出像素级一致）。
nonisolated enum RideShareAspectRatio: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    /// 4:5 竖幅（基准 `400×500`，`@3x` 导出 `1200×1500`）。
    case portrait4x5
    /// 9:16 竖屏故事（基准 `360×640`，`@3x` 导出 `1080×1920`）。
    case story9x16

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .portrait4x5: "4:5"
        case .story9x16: "9:16"
        }
    }

    /// SwiftUI 逻辑基准画布尺寸（pt）。
    var canvasSize: CGSize {
        switch self {
        case .portrait4x5:
            CGSize(width: 400, height: 500)
        case .story9x16:
            CGSize(width: 360, height: 640)
        }
    }

    /// 导出渲染倍率（固定 `@3x` 超清输出）。
    var exportScale: CGFloat { 3.0 }

    /// `@3x` 导出精确像素尺寸。
    var exportPixelSize: CGSize {
        CGSize(
            width: canvasSize.width * exportScale,
            height: canvasSize.height * exportScale
        )
    }

    var exportPixelWidth: Int {
        Int(exportPixelSize.width.rounded())
    }

    var exportPixelHeight: Int {
        Int(exportPixelSize.height.rounded())
    }

    var widthToHeightRatio: CGFloat {
        canvasSize.width / canvasSize.height
    }
}

/// 海报画布材质基调（纯净白 `#FFFFFF` 与哑光纯黑 `#0B0B0D`）。
nonisolated enum RideShareSurfaceTone: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    /// 纯净画廊白 `#FFFFFF`。
    case paperLight
    /// 哑光纯黑 `#0B0B0D`。
    case carbonDark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .paperLight: "纯白"
        case .carbonDark: "碳黑"
        }
    }
}

/// 骑行海报可选核心指标类型。
nonisolated enum RideShareMetricKind: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    case distance
    case averageSpeed
    case movingTime
    case elevationGain
    case averagePower
    case calories
    case averageCadence
    case averageHeartRate
    case dominantGear
    case totalShifts

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .distance: "距离"
        case .averageSpeed: "平均速度"
        case .movingTime: "移动时间"
        case .elevationGain: "累计爬升"
        case .averagePower: "平均功率"
        case .calories: "卡路里"
        case .averageCadence: "平均踏频"
        case .averageHeartRate: "平均心率"
        case .dominantGear: "主力齿比"
        case .totalShifts: "总换挡"
        }
    }

    var compactLabel: String {
        switch self {
        case .distance: "距离"
        case .averageSpeed: "均速"
        case .movingTime: "移动时间"
        case .elevationGain: "爬升"
        case .averagePower: "均功"
        case .calories: "消耗"
        case .averageCadence: "均踏频"
        case .averageHeartRate: "均心率"
        case .dominantGear: "主齿比"
        case .totalShifts: "换挡"
        }
    }

    var unit: String? {
        switch self {
        case .distance: "km"
        case .averageSpeed: "km/h"
        case .movingTime: nil
        case .elevationGain: "m"
        case .averagePower: "W"
        case .calories: "kcal"
        case .averageCadence: "RPM"
        case .averageHeartRate: "bpm"
        case .dominantGear: nil
        case .totalShifts: "次"
        }
    }
}

/// 海报底图风格（用于地图快照服务与模板联动，按明暗风格严格隔离缓存键）。
nonisolated enum RideShareMapSnapshotStyle: String, CaseIterable, Identifiable, Sendable, Hashable, Codable {
    /// 100% 零文字纯卫星航拍底图。
    case satelliteNoLabels
    /// 午夜暗黑低噪路网（`.dark`）。
    case darkRoadNetwork
    /// 高调极简白纸路网（`.light` 去色柔化）。
    case lightRoadNetwork

    var id: String { rawValue }
}

/// 地图快照构图留白边距比例（让轨迹避开顶部字标与底部数据排版区）。
nonisolated struct RideShareMapFraming: Sendable, Equatable, Hashable, Codable {
    let topInsetFraction: Double
    let bottomInsetFraction: Double
    let horizontalInsetFraction: Double

    init(
        topInsetFraction: Double,
        bottomInsetFraction: Double,
        horizontalInsetFraction: Double
    ) {
        self.topInsetFraction = min(max(topInsetFraction, 0.04), 0.40)
        self.bottomInsetFraction = min(max(bottomInsetFraction, 0.04), 0.48)
        self.horizontalInsetFraction = min(max(horizontalInsetFraction, 0.06), 0.35)
    }

    /// 航拍大片构图：底部预留较大空间承托标题与三列大数字，轨迹视觉居中偏上。
    static let editorialBottomSafe = RideShareMapFraming(
        topInsetFraction: 0.14,
        bottomInsetFraction: 0.34,
        horizontalInsetFraction: 0.13
    )

    /// 午夜路网构图：上下均衡留白，避开顶部日期栏与底部四列数据条。
    static let midnightBottomSafe = RideShareMapFraming(
        topInsetFraction: 0.16,
        bottomInsetFraction: 0.27,
        horizontalInsetFraction: 0.12
    )

    /// 几何赛道居中卡片构图：四周对称舒展留白。
    static let centeredCard = RideShareMapFraming(
        topInsetFraction: 0.14,
        bottomInsetFraction: 0.14,
        horizontalInsetFraction: 0.14
    )
}

/// 骑行海报工坊配置快照（驱动预览与 `@3x` 导出）。
nonisolated struct RideSharePosterConfiguration: Sendable, Equatable, Hashable {
    var template: RideSharePosterTemplate
    var aspectRatio: RideShareAspectRatio
    var surfaceTone: RideShareSurfaceTone
    var selectedMetrics: [RideShareMetricKind]
    var showsWatermark: Bool
    var photoScale: CGFloat
    var photoOffset: CGSize

    init(
        template: RideSharePosterTemplate = .satelliteEditorial,
        aspectRatio: RideShareAspectRatio = .portrait4x5,
        surfaceTone: RideShareSurfaceTone? = nil,
        selectedMetrics: [RideShareMetricKind] = [.distance, .averageSpeed, .movingTime, .elevationGain],
        showsWatermark: Bool = true,
        photoScale: CGFloat = 1.0,
        photoOffset: CGSize = .zero
    ) {
        self.template = template
        self.aspectRatio = aspectRatio
        self.surfaceTone = surfaceTone ?? template.defaultSurfaceTone
        self.selectedMetrics = selectedMetrics
        self.showsWatermark = showsWatermark
        self.photoScale = photoScale
        self.photoOffset = photoOffset
    }

    /// 经安全边界夹逼的照片缩放倍率（`1.0 ... 3.0`）。
    var clampedPhotoScale: CGFloat {
        RideSharePhotoFraming.clampedScale(photoScale)
    }

    /// 经有限值保护的照片平移偏移量。
    var safePhotoOffset: CGSize {
        CGSize(
            width: photoOffset.width.isFinite ? photoOffset.width : 0,
            height: photoOffset.height.isFinite ? photoOffset.height : 0
        )
    }

    /// 切换模板，同时完整保留当前画幅、已选指标、水印开关与照片构图参数。
    /// - Parameter preferredSurfaceTone: 纸白/碳黑可切换模板的目标色调；缺省时沿用当前纯色模板色调或切至目标模板默认色调。
    mutating func selectTemplate(
        _ newTemplate: RideSharePosterTemplate,
        preferredSurfaceTone: RideShareSurfaceTone? = nil
    ) {
        let wasSurfaceToneTemplate = template.supportsSurfaceTone
        template = newTemplate
        if newTemplate.supportsSurfaceTone {
            if let preferredSurfaceTone {
                surfaceTone = preferredSurfaceTone
            } else if !wasSurfaceToneTemplate {
                surfaceTone = newTemplate.defaultSurfaceTone
            }
        } else {
            surfaceTone = newTemplate.defaultSurfaceTone
        }
    }

    /// 清理 `selectedMetrics` 中的不可用项与重复项，若清空则自动回落至有效默认项。
    mutating func sanitizeSelectedMetrics(
        availableMetrics: [RideShareMetricKind],
        fallbackDefaults: [RideShareMetricKind] = []
    ) {
        let availableSet = Set(availableMetrics)
        var sanitized: [RideShareMetricKind] = []
        var seen: Set<RideShareMetricKind> = []

        for kind in selectedMetrics where availableSet.contains(kind) && !seen.contains(kind) {
            seen.insert(kind)
            sanitized.append(kind)
        }

        if sanitized.isEmpty {
            for kind in fallbackDefaults where availableSet.contains(kind) && !seen.contains(kind) {
                seen.insert(kind)
                sanitized.append(kind)
            }
        }

        if sanitized.isEmpty, let first = availableMetrics.first {
            sanitized = [first]
        }

        selectedMetrics = sanitized
    }

    /// 返回按可用性过滤、去重并裁剪至当前模板上限的有效指标清单。
    static func effectiveSelectedMetrics(
        from selectedMetrics: [RideShareMetricKind],
        availableMetrics: [RideShareMetricKind],
        maxCount: Int
    ) -> [RideShareMetricKind] {
        let cap = max(1, maxCount)
        let availableSet = Set(availableMetrics)
        var effective: [RideShareMetricKind] = []
        var seen: Set<RideShareMetricKind> = []

        for kind in selectedMetrics where availableSet.contains(kind) && !seen.contains(kind) {
            seen.insert(kind)
            effective.append(kind)
            if effective.count >= cap {
                break
            }
        }
        return effective
    }

    /// 返回当前模板配额下的默认指标清单（`3`/`4`/`6` 项模板均立即可编辑）。
    static func defaultSelectedMetrics(
        for payload: RideSharePosterPayload,
        template: RideSharePosterTemplate
    ) -> [RideShareMetricKind] {
        effectiveSelectedMetrics(
            from: payload.defaultSelectedMetrics,
            availableMetrics: payload.availableMetrics,
            maxCount: template.maxDisplayedMetrics
        )
    }

    /// 勾选或取消勾选某项骑行指标（按当前模板上限截断有效集合，保证至少保留 1 项且取消 1 项后立即可替换）。
    /// - Returns: 是否实际发生了勾选状态变更。
    @discardableResult
    mutating func toggleMetric(
        _ kind: RideShareMetricKind,
        availableMetrics: [RideShareMetricKind],
        maxCount: Int
    ) -> Bool {
        let cap = max(1, maxCount)
        var working = Self.effectiveSelectedMetrics(
            from: selectedMetrics,
            availableMetrics: availableMetrics,
            maxCount: cap
        )
        guard availableMetrics.contains(kind) else {
            return false
        }

        if let existingIndex = working.firstIndex(of: kind) {
            guard working.count > 1 else {
                return false
            }
            working.remove(at: existingIndex)
            selectedMetrics = working
            return true
        }

        guard working.count < cap else {
            return false
        }
        working.append(kind)
        selectedMetrics = working
        return true
    }

    /// 勾选或取消勾选某项骑行指标（自动过滤不可用指标，并严格保证至少保留 1 项以防空卡片）。
    /// - Returns: 是否实际发生了勾选状态变更。
    @discardableResult
    mutating func toggleMetric(
        _ kind: RideShareMetricKind,
        availableMetrics: [RideShareMetricKind]
    ) -> Bool {
        sanitizeSelectedMetrics(availableMetrics: availableMetrics)
        guard availableMetrics.contains(kind) else {
            return false
        }

        if let existingIndex = selectedMetrics.firstIndex(of: kind) {
            guard selectedMetrics.count > 1 else {
                return false
            }
            selectedMetrics.remove(at: existingIndex)
            return true
        }

        selectedMetrics.append(kind)
        return true
    }

    /// 复位实拍照片构图变换至默认居中铺满状态。
    mutating func resetPhotoFraming() {
        photoScale = RideSharePhotoFraming.minScale
        photoOffset = .zero
    }

    /// 按当前画幅与照片尺寸重新夹逼构图缩放和偏移（如切换 `4:5` ↔ `9:16` 后防止露边）。
    mutating func clampPhotoFraming(photoSize: CGSize?) {
        let clamped = RideSharePhotoFraming.clampedTransform(
            scale: photoScale,
            offset: photoOffset,
            photoSize: photoSize,
            canvasSize: aspectRatio.canvasSize
        )
        photoScale = clamped.scale
        photoOffset = clamped.offset
    }

    /// 根据当前骑行载荷生成推荐默认配置。
    static func defaultConfiguration(
        for payload: RideSharePosterPayload,
        template: RideSharePosterTemplate = .satelliteEditorial,
        aspectRatio: RideShareAspectRatio = .portrait4x5
    ) -> RideSharePosterConfiguration {
        RideSharePosterConfiguration(
            template: template,
            aspectRatio: aspectRatio,
            surfaceTone: template.defaultSurfaceTone,
            selectedMetrics: payload.defaultSelectedMetrics,
            showsWatermark: true,
            photoScale: 1.0,
            photoOffset: .zero
        )
    }

    /// 按模板配额与载荷可用性解析最终展示的指标序列（去重、过滤不可用条件指标，缺失时回落载荷默认优选）。
    func resolvedMetrics(
        for payload: RideSharePosterPayload,
        limit: Int? = nil
    ) -> [RideShareMetricItem] {
        let cap = max(1, limit ?? template.maxDisplayedMetrics)
        let availableSet = Set(payload.availableMetrics)

        var orderedKinds: [RideShareMetricKind] = []
        var seen: Set<RideShareMetricKind> = []

        for kind in selectedMetrics where availableSet.contains(kind) && !seen.contains(kind) {
            seen.insert(kind)
            orderedKinds.append(kind)
            if orderedKinds.count >= cap {
                break
            }
        }

        if orderedKinds.isEmpty {
            for kind in payload.defaultSelectedMetrics where availableSet.contains(kind) && !seen.contains(kind) {
                seen.insert(kind)
                orderedKinds.append(kind)
                if orderedKinds.count >= cap {
                    break
                }
            }
        }

        return orderedKinds.compactMap { payload.metricItem(for: $0) }
    }
}

// MARK: - 归一化几何与海拔剖面

/// 归一化二维坐标点（`x, y ∈ [0, 1]`）。
nonisolated struct RideShareNormalizedPoint: Sendable, Equatable, Hashable {
    let x: Double
    let y: Double
}

/// 等比例投影归一化后的骑行矢量轨迹几何。
/// - 坐标系约定：`x = 0` 最西、`x = 1` 最东；`y = 0` 最北（画布上方）、`y = 1` 最南（画布下方）。
/// - 内部按 `cos(meanLatitudeRadians)` 修正经度缩放，并在单位正方形 `[0, 1] × [0, 1]` 内等比居中，绝不变形。
nonisolated struct RideShareRouteGeometry: Sendable, Equatable {
    let points: [RideShareNormalizedPoint]
    /// 轨迹在 `[0, 1] × [0, 1]` 内的实际归一化宽度（`0...1`）。
    let normalizedWidth: Double
    /// 轨迹在 `[0, 1] × [0, 1]` 内的实际归一化高度（`0...1`）。
    let normalizedHeight: Double
    /// 经纬度投影修正后的真实宽高比（`width / height`，退化或无轨迹时为 `1.0`）。
    let projectedAspectRatio: Double

    static let empty = RideShareRouteGeometry(
        points: [],
        normalizedWidth: 0,
        normalizedHeight: 0,
        projectedAspectRatio: 1.0
    )

    var hasDrawablePath: Bool {
        points.count >= 2 && (normalizedWidth > 1e-6 || normalizedHeight > 1e-6)
    }

    var isSinglePoint: Bool {
        points.count == 1 || (points.count >= 2 && normalizedWidth <= 1e-6 && normalizedHeight <= 1e-6)
    }
}

/// 归一化海拔剖面剪影数据。
/// - 坐标系约定：`x ∈ [0, 1]` 表示行程进度（左到右）；`y ∈ [0, 1]` 表示归一化相对高度（`0` 底部最低，`1` 顶部最高）。
nonisolated struct RideShareElevationProfile: Sendable, Equatable {
    let points: [RideShareNormalizedPoint]
    let minAltitudeMeters: Double
    let maxAltitudeMeters: Double

    static let empty = RideShareElevationProfile(
        points: [],
        minAltitudeMeters: 0,
        maxAltitudeMeters: 0
    )

    var elevationSpanMeters: Double {
        max(0, maxAltitudeMeters - minAltitudeMeters)
    }

    var isDrawable: Bool {
        points.count >= 2
    }
}

/// 纯逻辑几何归一化与海报数据构建器。
nonisolated enum RideShareGeometryBuilder: Sendable {
    /// 矢量轨迹最大抽稀点数。
    static let maxRoutePoints: Int = 360
    /// 海拔剪影最大抽稀点数。
    static let maxElevationPoints: Int = 72
    /// 平缓路况最小视觉高差跨度（米），防止 1~2m 气压微抖动被放大为锯齿陡峰。
    static let minimumFlatElevationVisualSpanMeters: Double = 24.0

    /// 将 WGS-84 轨迹点按 `cos(meanLatitudeRadians)` 等比投影，平滑抽稀至最多 360 点，
    /// 并归一化居中至 `[0, 1] × [0, 1]`，妥善兼容 0 点 / 单点 / 静止重合点。
    static func buildRouteGeometry(
        from trackPoints: [TrackPoint],
        maxPoints: Int = maxRoutePoints
    ) -> RideShareRouteGeometry {
        let validPoints = trackPoints.filter {
            $0.latitude.isFinite
                && $0.longitude.isFinite
                && abs($0.latitude) <= 90.0
                && abs($0.longitude) <= 180.0
        }

        guard !validPoints.isEmpty else {
            return .empty
        }

        if validPoints.count == 1 {
            return RideShareRouteGeometry(
                points: [RideShareNormalizedPoint(x: 0.5, y: 0.5)],
                normalizedWidth: 0,
                normalizedHeight: 0,
                projectedAspectRatio: 1.0
            )
        }

        let targetCount = max(2, maxPoints)
        let sampled = RouteUniformSampler.sample(validPoints, maxCount: targetCount)

        var minLat = Double.infinity
        var maxLat = -Double.infinity
        for point in sampled {
            minLat = min(minLat, point.latitude)
            maxLat = max(maxLat, point.latitude)
        }
        let meanLatitudeRadians = ((minLat + maxLat) * 0.5) * .pi / 180.0
        let cosLatitude = max(cos(meanLatitudeRadians), 1e-4)

        // 先转至局部平面米级等比坐标（东向乘以 cos(meanLat)，北向取负以对齐画布向下为正的 y 轴）
        var projected: [(x: Double, y: Double)] = sampled.map { point in
            (x: point.longitude * cosLatitude, y: -point.latitude)
        }

        // 轻度 3 点平滑（严格保留起终点），柔化单秒 GPS 拐角毛刺
        if projected.count >= 3 {
            var smoothed = projected
            for index in 1..<(projected.count - 1) {
                let prev = projected[index - 1]
                let curr = projected[index]
                let next = projected[index + 1]
                smoothed[index] = (
                    x: prev.x * 0.25 + curr.x * 0.50 + next.x * 0.25,
                    y: prev.y * 0.25 + curr.y * 0.50 + next.y * 0.25
                )
            }
            projected = smoothed
        }

        var minX = Double.infinity
        var maxX = -Double.infinity
        var minY = Double.infinity
        var maxY = -Double.infinity
        for point in projected {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }

        let spanX = maxX - minX
        let spanY = maxY - minY
        let maxSpan = max(spanX, spanY)

        guard maxSpan > 1e-9 else {
            return RideShareRouteGeometry(
                points: [RideShareNormalizedPoint(x: 0.5, y: 0.5)],
                normalizedWidth: 0,
                normalizedHeight: 0,
                projectedAspectRatio: 1.0
            )
        }

        let normWidth = spanX / maxSpan
        let normHeight = spanY / maxSpan
        let offsetX = (1.0 - normWidth) * 0.5
        let offsetY = (1.0 - normHeight) * 0.5

        let normalizedPoints = projected.map { point in
            let nx = min(max(offsetX + (point.x - minX) / maxSpan, 0.0), 1.0)
            let ny = min(max(offsetY + (point.y - minY) / maxSpan, 0.0), 1.0)
            return RideShareNormalizedPoint(x: nx, y: ny)
        }

        let aspectRatio: Double = if spanY > 1e-9 {
            spanX / spanY
        } else {
            1.0
        }

        return RideShareRouteGeometry(
            points: normalizedPoints,
            normalizedWidth: normWidth,
            normalizedHeight: normHeight,
            projectedAspectRatio: aspectRatio
        )
    }

    /// 提取最多 72 个平滑归一化海拔剪影点；海拔变化极小时以基准跨度压平，呈现自然平缓线条。
    static func buildElevationProfile(
        from trackPoints: [TrackPoint],
        maxPoints: Int = maxElevationPoints
    ) -> RideShareElevationProfile {
        let validPoints = trackPoints.filter { $0.altitude.isFinite }
        guard validPoints.count >= 2 else {
            return .empty
        }

        let despikedRawAltitudes = AltitudeGradeProcessor.despikeAltitudes(
            validPoints.map(\.altitude),
            distances: validPoints.map(\.distanceFromStart),
            timestamps: validPoints.map(\.timestamp)
        )
        let despikedPaired: [(point: TrackPoint, altitude: Double)] = zip(validPoints, despikedRawAltitudes).map {
            (point: $0, altitude: $1)
        }
        let targetCount = max(2, maxPoints)
        let sampledPairs = RouteUniformSampler.sample(despikedPaired, maxCount: targetCount)
        let sampled = sampledPairs.map(\.point)

        // 按累计里程计算横轴进度（若里程未递增或全 0，则优雅回退为均匀索引进度）
        let firstDistance = sampled.first?.distanceFromStart ?? 0
        let lastDistance = sampled.last?.distanceFromStart ?? 0
        let totalDistanceSpan = (lastDistance.isFinite && firstDistance.isFinite)
            ? max(0, lastDistance - firstDistance)
            : 0
        let useDistanceAxis = totalDistanceSpan > 1.0

        var altitudes = sampledPairs.map(\.altitude)
        // 两轮轻度三角核平滑，得到杂志级流畅山脊线条
        if altitudes.count >= 3 {
            for _ in 0..<2 {
                var next = altitudes
                for index in 1..<(altitudes.count - 1) {
                    next[index] = altitudes[index - 1] * 0.25 + altitudes[index] * 0.50 + altitudes[index + 1] * 0.25
                }
                altitudes = next
            }
        }

        var minAlt = Double.infinity
        var maxAlt = -Double.infinity
        for alt in altitudes {
            minAlt = min(minAlt, alt)
            maxAlt = max(maxAlt, alt)
        }
        guard minAlt.isFinite, maxAlt.isFinite else {
            return .empty
        }

        let rawSpan = max(0, maxAlt - minAlt)
        let lastIndexDouble = Double(max(1, sampled.count - 1))

        var normalizedPoints: [RideShareNormalizedPoint] = []
        normalizedPoints.reserveCapacity(sampled.count)

        if rawSpan < 8.0 {
            // 平缓路况：以 24m 基准跨度围绕均值映射在 0.42 附近，自然克制不夸张
            let midAlt = (minAlt + maxAlt) * 0.5
            let visualSpan = max(rawSpan, minimumFlatElevationVisualSpanMeters)
            let baseLevel = 0.42

            for (index, point) in sampled.enumerated() {
                let x = normalizedProgressX(
                    index: index,
                    lastIndexDouble: lastIndexDouble,
                    point: point,
                    firstDistance: firstDistance,
                    totalDistanceSpan: totalDistanceSpan,
                    useDistanceAxis: useDistanceAxis
                )
                let delta = (altitudes[index] - midAlt) / visualSpan
                let y = min(max(baseLevel + delta * 0.55, 0.14), 0.88)
                normalizedPoints.append(RideShareNormalizedPoint(x: x, y: y))
            }
        } else {
            // 明显起伏：映射到 [0.14, 0.94]，底部保留自然山体厚度，顶部保留透气留白
            for (index, point) in sampled.enumerated() {
                let x = normalizedProgressX(
                    index: index,
                    lastIndexDouble: lastIndexDouble,
                    point: point,
                    firstDistance: firstDistance,
                    totalDistanceSpan: totalDistanceSpan,
                    useDistanceAxis: useDistanceAxis
                )
                let ratio = (altitudes[index] - minAlt) / rawSpan
                let y = min(max(0.14 + ratio * 0.80, 0.14), 0.94)
                normalizedPoints.append(RideShareNormalizedPoint(x: x, y: y))
            }
        }

        return RideShareElevationProfile(
            points: normalizedPoints,
            minAltitudeMeters: minAlt,
            maxAltitudeMeters: maxAlt
        )
    }

    // MARK: - 内部采样辅助

    private static func normalizedProgressX(
        index: Int,
        lastIndexDouble: Double,
        point: TrackPoint,
        firstDistance: Double,
        totalDistanceSpan: Double,
        useDistanceAxis: Bool
    ) -> Double {
        if index == 0 { return 0.0 }
        if Double(index) >= lastIndexDouble { return 1.0 }
        if useDistanceAxis, point.distanceFromStart.isFinite {
            let raw = (point.distanceFromStart - firstDistance) / totalDistanceSpan
            return min(max(raw, 0.0), 1.0)
        }
        return min(max(Double(index) / lastIndexDouble, 0.0), 1.0)
    }
}

// MARK: - 骑行海报数据载荷

/// 单个格式化后的海报指标项。
nonisolated struct RideShareMetricItem: Identifiable, Sendable, Equatable, Hashable {
    let kind: RideShareMetricKind
    let label: String
    let compactLabel: String
    let value: String
    let unit: String?

    var id: RideShareMetricKind { kind }

    /// 紧凑单行表达（用于小票清单右列，如 `23.90 km`、`50:22`、`86 RPM`）。
    var formattedInline: String {
        if let unit, !unit.isEmpty {
            return "\(value) \(unit)"
        }
        return value
    }
}

/// 与 SwiftData 解耦的纯值类型骑行摘要快照（供 `RideSharePosterPayload` 与离线测试使用）。
nonisolated struct RideShareRideSnapshot: Sendable, Equatable {
    let id: UUID
    let title: String
    let locationName: String?
    let startDate: Date
    let updatedAt: Date
    let totalDistance: Double
    let movingTime: TimeInterval
    let totalElevationGain: Double
    let averageMovingSpeed: Double
    let averagePower: Double?
    let activeCalories: Double
    let averageCadence: Int?
    let averageHeartRate: Int?

    init(
        id: UUID = UUID(),
        title: String,
        locationName: String? = nil,
        startDate: Date,
        updatedAt: Date? = nil,
        totalDistance: Double,
        movingTime: TimeInterval,
        totalElevationGain: Double,
        averageMovingSpeed: Double,
        averagePower: Double? = nil,
        activeCalories: Double = 0,
        averageCadence: Int? = nil,
        averageHeartRate: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.locationName = locationName
        self.startDate = startDate
        self.updatedAt = updatedAt ?? startDate
        self.totalDistance = totalDistance
        self.movingTime = movingTime
        self.totalElevationGain = totalElevationGain
        self.averageMovingSpeed = averageMovingSpeed
        self.averagePower = averagePower
        self.activeCalories = activeCalories
        self.averageCadence = averageCadence
        self.averageHeartRate = averageHeartRate
    }

    @MainActor
    init(ride: RideRecord) {
        self.init(
            id: ride.id,
            title: ride.title,
            locationName: ride.locationName,
            startDate: ride.startDate,
            updatedAt: ride.updatedAt,
            totalDistance: ride.totalDistance,
            movingTime: ride.movingTime,
            totalElevationGain: ride.totalElevationGain,
            averageMovingSpeed: ride.averageMovingSpeed,
            averagePower: ride.averagePower,
            activeCalories: ride.activeCalories,
            averageCadence: ride.averageCadence,
            averageHeartRate: ride.averageHeartRate
        )
    }
}

/// 骑行海报渲染所需的完整不可变数据载荷。
nonisolated struct RideSharePosterPayload: Sendable, Equatable {
    let rideID: UUID
    let updatedAt: Date
    let title: String
    /// 简洁点分日期（如 `2026.12.01`）。
    let dateText: String
    /// 简洁中文星期（如 `周二`）。
    let weekdayText: String
    /// 24 小时制发车时间（如 `07:32`）。
    let timeText: String
    /// 隐私安全地名（仅区县/城市级，绝不暴露街道门牌或小区名）。
    let locationText: String?
    /// 组合元信息副行（如 `2026.12.01 周二 · 滨湖区`）。
    let metaLine: String
    /// 6 位大写短编号（用于小票底栏归档标识，如 `#A1B2C3`）。
    let archivalTag: String
    let elevationGainMeters: Double
    let routeGeometry: RideShareRouteGeometry
    let elevationProfile: RideShareElevationProfile
    let availableMetrics: [RideShareMetricKind]
    let defaultSelectedMetrics: [RideShareMetricKind]
    let metricsByKind: [RideShareMetricKind: RideShareMetricItem]

    /// 根据纯值类型快照与原始 WGS-84 轨迹构建海报数据载荷。
    static func build(
        from snapshot: RideShareRideSnapshot,
        trackPoints: [TrackPoint],
        fallbackDrivetrain: Di2DrivetrainConfig? = nil,
        calendar: Calendar = .current
    ) -> RideSharePosterPayload {
        let trimmedTitle = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTitle = trimmedTitle.isEmpty ? "户外骑行" : trimmedTitle

        let dateInfo = formatDateInfo(snapshot.startDate, calendar: calendar)
        let safeLocation = sanitizePrivacyLocation(snapshot.locationName)
        let metaLine: String = if let safeLocation {
            "\(dateInfo.dateText) \(dateInfo.weekdayText) · \(safeLocation)"
        } else {
            "\(dateInfo.dateText) \(dateInfo.weekdayText)"
        }

        let geometry = RideShareGeometryBuilder.buildRouteGeometry(from: trackPoints)
        let elevation = RideShareGeometryBuilder.buildElevationProfile(from: trackPoints)

        let hasValidPower: Bool = {
            guard let power = snapshot.averagePower, power.isFinite, power > 0 else { return false }
            return true
        }()
        // 当持久化字段缺失时从轨迹点兜底重算非零均踏频（与详情页口径严格一致）
        let resolvedAverageCadence: Int? = {
            if let cadence = snapshot.averageCadence,
               cadence > 0,
               Double(cadence) <= CadenceMetricsProcessor.maxValidRPM {
                return cadence
            }
            return CadenceMetricsProcessor.summarize(trackPoints: trackPoints).averageCadence
        }()
        let hasValidCadence = resolvedAverageCadence != nil
        let hasValidHeartRate: Bool = {
            guard let hr = snapshot.averageHeartRate else { return false }
            return PhysiologyBounds.isValidHeartRateSample(hr)
        }()
        let gearSummary = RideGearAnalyticsProcessor.analyze(
            trackPoints: trackPoints,
            fallbackDrivetrain: fallbackDrivetrain
        )

        // 可用指标列表（按清晰顺序排列，条件传感器指标仅在有效时开放）
        var available: [RideShareMetricKind] = [
            .distance,
            .averageSpeed,
            .movingTime,
            .elevationGain,
        ]
        if hasValidPower {
            available.append(.averagePower)
        }
        available.append(.calories)
        if hasValidCadence {
            available.append(.averageCadence)
        }
        if hasValidHeartRate {
            available.append(.averageHeartRate)
        }
        if gearSummary != nil {
            available.append(.dominantGear)
            available.append(.totalShifts)
        }

        // 智能默认优选 3–6 项：前 3 项锁定核心骑行数据，随后优先纳入有效心率/踏频/爬升/功率/消耗
        var defaults: [RideShareMetricKind] = [
            .distance,
            .averageSpeed,
            .movingTime,
            .elevationGain,
        ]
        if hasValidHeartRate {
            defaults.append(.averageHeartRate)
        }
        if hasValidCadence {
            defaults.append(.averageCadence)
        }
        if defaults.count < 6, hasValidPower {
            defaults.append(.averagePower)
        }
        if defaults.count < 6 {
            defaults.append(.calories)
        }
        if defaults.count > 6 {
            defaults = Array(defaults.prefix(6))
        }

        var metricsByKind: [RideShareMetricKind: RideShareMetricItem] = [
            .distance: RideShareMetricItem(
                kind: .distance,
                label: RideShareMetricKind.distance.displayName,
                compactLabel: RideShareMetricKind.distance.compactLabel,
                value: formatDistanceKm(snapshot.totalDistance),
                unit: RideShareMetricKind.distance.unit
            ),
            .averageSpeed: RideShareMetricItem(
                kind: .averageSpeed,
                label: RideShareMetricKind.averageSpeed.displayName,
                compactLabel: RideShareMetricKind.averageSpeed.compactLabel,
                value: formatSpeedKmh(snapshot.averageMovingSpeed),
                unit: RideShareMetricKind.averageSpeed.unit
            ),
            .movingTime: RideShareMetricItem(
                kind: .movingTime,
                label: RideShareMetricKind.movingTime.displayName,
                compactLabel: RideShareMetricKind.movingTime.compactLabel,
                value: RideMetricsFormatter.detailDuration(snapshot.movingTime),
                unit: nil
            ),
            .elevationGain: RideShareMetricItem(
                kind: .elevationGain,
                label: RideShareMetricKind.elevationGain.displayName,
                compactLabel: RideShareMetricKind.elevationGain.compactLabel,
                value: formatIntegerMetric(snapshot.totalElevationGain),
                unit: RideShareMetricKind.elevationGain.unit
            ),
            .averagePower: RideShareMetricItem(
                kind: .averagePower,
                label: RideShareMetricKind.averagePower.displayName,
                compactLabel: RideShareMetricKind.averagePower.compactLabel,
                value: hasValidPower ? formatIntegerMetric(snapshot.averagePower ?? 0) : "--",
                unit: RideShareMetricKind.averagePower.unit
            ),
            .calories: RideShareMetricItem(
                kind: .calories,
                label: RideShareMetricKind.calories.displayName,
                compactLabel: RideShareMetricKind.calories.compactLabel,
                value: formatIntegerMetric(snapshot.activeCalories),
                unit: RideShareMetricKind.calories.unit
            ),
            .averageCadence: RideShareMetricItem(
                kind: .averageCadence,
                label: RideShareMetricKind.averageCadence.displayName,
                compactLabel: RideShareMetricKind.averageCadence.compactLabel,
                value: resolvedAverageCadence.map(String.init) ?? "--",
                unit: RideShareMetricKind.averageCadence.unit
            ),
            .averageHeartRate: RideShareMetricItem(
                kind: .averageHeartRate,
                label: RideShareMetricKind.averageHeartRate.displayName,
                compactLabel: RideShareMetricKind.averageHeartRate.compactLabel,
                value: hasValidHeartRate ? String(snapshot.averageHeartRate ?? 0) : "--",
                unit: RideShareMetricKind.averageHeartRate.unit
            ),
        ]
        if let gearSummary {
            metricsByKind[.dominantGear] = RideShareMetricItem(
                kind: .dominantGear,
                label: RideShareMetricKind.dominantGear.displayName,
                compactLabel: RideShareMetricKind.dominantGear.compactLabel,
                value: gearSummary.mostUsedCog.combinationText,
                unit: RideShareMetricKind.dominantGear.unit
            )
            metricsByKind[.totalShifts] = RideShareMetricItem(
                kind: .totalShifts,
                label: RideShareMetricKind.totalShifts.displayName,
                compactLabel: RideShareMetricKind.totalShifts.compactLabel,
                value: String(gearSummary.totalShifts),
                unit: RideShareMetricKind.totalShifts.unit
            )
        }

        let shortID = String(snapshot.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).uppercased()

        return RideSharePosterPayload(
            rideID: snapshot.id,
            updatedAt: snapshot.updatedAt,
            title: safeTitle,
            dateText: dateInfo.dateText,
            weekdayText: dateInfo.weekdayText,
            timeText: dateInfo.timeText,
            locationText: safeLocation,
            metaLine: metaLine,
            archivalTag: "#\(shortID)",
            elevationGainMeters: snapshot.totalElevationGain.isFinite ? max(0, snapshot.totalElevationGain) : 0,
            routeGeometry: geometry,
            elevationProfile: elevation,
            availableMetrics: available,
            defaultSelectedMetrics: defaults,
            metricsByKind: metricsByKind
        )
    }

    /// 便捷主线程构造：直接从 SwiftData `RideRecord` 与已加载轨迹构建载荷。
    @MainActor
    static func build(
        from ride: RideRecord,
        trackPoints: [TrackPoint],
        fallbackDrivetrain: Di2DrivetrainConfig? = nil,
        calendar: Calendar = .current
    ) -> RideSharePosterPayload {
        build(
            from: RideShareRideSnapshot(ride: ride),
            trackPoints: trackPoints,
            fallbackDrivetrain: fallbackDrivetrain,
            calendar: calendar
        )
    }

    func metricItem(for kind: RideShareMetricKind) -> RideShareMetricItem? {
        metricsByKind[kind]
    }

    // MARK: - 日期、隐私地名与纯逻辑数值格式化

    private static let streetLevelTokens: [String] = [
        "大道", "公路", "街道", "路", "街", "巷", "弄", "胡同", "里",
        "号", "小区", "社区", "花园", "新村", "广场", "大厦", "中心",
        "栋", "幢", "座", "单元", "室", "楼", "院", "村",
    ]

    /// 仅基于 `ride.locationName` 提取隐私安全区县/城市地名，剔除国家后缀并绝不暴露街道门牌与小区名。
    static func sanitizePrivacyLocation(_ raw: String?) -> String? {
        guard let cleaned = RideMetricsFormatter.cleanedLocationName(raw) else {
            return nil
        }

        let segments = cleaned
            .components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var safeSegments: [String] = []
        for segment in segments {
            let containsStreetDetail = streetLevelTokens.contains { segment.contains($0) }
                || segment.rangeOfCharacter(from: .decimalDigits) != nil

            if containsStreetDetail {
                if let district = extractPrivacyDistrict(from: segment),
                   !safeSegments.contains(district) {
                    safeSegments.append(district)
                }
                continue
            }

            if !safeSegments.contains(segment) {
                safeSegments.append(segment)
            }
        }

        guard !safeSegments.isEmpty else {
            return extractPrivacyDistrict(from: cleaned)
        }
        return safeSegments.prefix(2).joined(separator: " · ")
    }

    private static func extractPrivacyDistrict(from text: String) -> String? {
        if let cityRange = text.range(of: "市") {
            let afterCity = String(text[cityRange.upperBound...])
            if let district = RideLocationResolver.extractDistrict(from: afterCity, cityName: nil) {
                return district
            }
            let prefixUpToCity = String(text[..<cityRange.upperBound])
            let cityToken: String
            if let provinceEnd = prefixUpToCity.range(of: "自治区")?.upperBound
                ?? prefixUpToCity.range(of: "省")?.upperBound {
                cityToken = String(prefixUpToCity[provinceEnd...])
            } else {
                cityToken = prefixUpToCity
            }
            if !cityToken.isEmpty,
               let district = RideLocationResolver.extractDistrict(from: text, cityName: cityToken) {
                return district
            }
        }
        return RideLocationResolver.extractDistrict(from: text, cityName: nil)
    }

    private static func formatDateInfo(
        _ date: Date,
        calendar: Calendar
    ) -> (dateText: String, weekdayText: String, timeText: String) {
        let comps = calendar.dateComponents([.year, .month, .day, .weekday, .hour, .minute], from: date)
        let year = comps.year ?? 2026
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0

        let weekday: String = switch comps.weekday {
        case 1: "周日"
        case 2: "周一"
        case 3: "周二"
        case 4: "周三"
        case 5: "周四"
        case 6: "周五"
        case 7: "周六"
        default: ""
        }

        let dateText = String(format: "%04d.%02d.%02d", year, month, day)
        let timeText = String(format: "%02d:%02d", hour, minute)
        return (dateText, weekday, timeText)
    }

    private static func formatDistanceKm(_ meters: Double) -> String {
        let km = max(0, meters.isFinite ? meters / 1000.0 : 0)
        return String(format: "%.2f", km)
    }

    private static func formatSpeedKmh(_ metersPerSecond: Double) -> String {
        let kmh = max(0, metersPerSecond.isFinite ? metersPerSecond * 3.6 : 0)
        return String(format: "%.1f", kmh)
    }

    private static func formatIntegerMetric(_ value: Double) -> String {
        let safe = max(0, value.isFinite ? value : 0)
        return String(Int(safe.rounded()))
    }
}

// MARK: - 照片构图手势换算与边界夹逼（纯逻辑，确保预览与 @3x 导出 1:1 对齐）

/// 照片在海报基准逻辑画布上的缩放与平移变换。
nonisolated struct RideSharePhotoTransform: Sendable, Equatable, Hashable {
    var scale: CGFloat
    var offset: CGSize

    static let identity = RideSharePhotoTransform(scale: RideSharePhotoFraming.minScale, offset: .zero)
}

/// 照片构图纯逻辑：将屏幕预览手势坐标换算至逻辑基准画布，并夹逼在零露边安全边界内。
nonisolated enum RideSharePhotoFraming: Sendable {
    static let minScale: CGFloat = 1.0
    static let maxScale: CGFloat = 3.0

    /// 计算缩放预览容器相对于逻辑基准画布的等比显示倍率（与 `RideSharePosterScaledPreview` 完全一致）。
    static func previewScale(previewSize: CGSize, canvasSize: CGSize) -> CGFloat {
        guard previewSize.width.isFinite, previewSize.height.isFinite,
              canvasSize.width.isFinite, canvasSize.height.isFinite,
              previewSize.width > 0, previewSize.height > 0,
              canvasSize.width > 0, canvasSize.height > 0 else {
            return 1.0
        }
        return min(previewSize.width / canvasSize.width, previewSize.height / canvasSize.height)
    }

    /// 将预览视图上的拖拽位移（屏幕 pt）按比例换算为基准逻辑画布位移（画布 pt）。
    static func canvasTranslation(
        fromPreviewTranslation previewTranslation: CGSize,
        previewSize: CGSize,
        canvasSize: CGSize
    ) -> CGSize {
        let dx = previewTranslation.width.isFinite ? previewTranslation.width : 0
        let dy = previewTranslation.height.isFinite ? previewTranslation.height : 0
        let scale = max(previewScale(previewSize: previewSize, canvasSize: canvasSize), 1e-4)
        return CGSize(width: dx / scale, height: dy / scale)
    }

    /// 夹逼照片缩放倍率至 `[1.0, 3.0]`。
    static func clampedScale(_ rawScale: CGFloat) -> CGFloat {
        guard rawScale.isFinite else { return minScale }
        return min(max(rawScale, minScale), maxScale)
    }

    /// 计算在 `scaledToFill + scaleEffect + offset` 渲染管线下，不露出黑边的最大允许逻辑偏移半径。
    static func maxAllowedOffset(
        photoSize: CGSize?,
        canvasSize: CGSize,
        scale: CGFloat
    ) -> CGSize {
        guard canvasSize.width.isFinite, canvasSize.height.isFinite,
              canvasSize.width > 0, canvasSize.height > 0 else {
            return .zero
        }

        let safeScale = clampedScale(scale)
        let filledSize: CGSize
        if let photoSize,
           photoSize.width.isFinite, photoSize.height.isFinite,
           photoSize.width > 0, photoSize.height > 0 {
            let fillFactor = max(canvasSize.width / photoSize.width, canvasSize.height / photoSize.height)
            filledSize = CGSize(
                width: photoSize.width * fillFactor,
                height: photoSize.height * fillFactor
            )
        } else {
            filledSize = canvasSize
        }

        let scaledWidth = filledSize.width * safeScale
        let scaledHeight = filledSize.height * safeScale

        return CGSize(
            width: max(0, (scaledWidth - canvasSize.width) * 0.5),
            height: max(0, (scaledHeight - canvasSize.height) * 0.5)
        )
    }

    /// 将给定缩放与偏移量夹逼到合法不露黑边区间。
    static func clampedTransform(
        scale: CGFloat,
        offset: CGSize,
        photoSize: CGSize?,
        canvasSize: CGSize
    ) -> RideSharePhotoTransform {
        let safeScale = clampedScale(scale)
        let maxOffset = maxAllowedOffset(
            photoSize: photoSize,
            canvasSize: canvasSize,
            scale: safeScale
        )
        let rawX = offset.width.isFinite ? offset.width : 0
        let rawY = offset.height.isFinite ? offset.height : 0
        let clampedX = min(max(rawX, -maxOffset.width), maxOffset.width)
        let clampedY = min(max(rawY, -maxOffset.height), maxOffset.height)

        return RideSharePhotoTransform(
            scale: safeScale,
            offset: CGSize(width: clampedX, height: clampedY)
        )
    }

    /// 综合应用预览区拖拽与双指缩放，输出像素级对齐基准画布且不露黑边的目标变换。
    static func applyingInteraction(
        base: RideSharePhotoTransform,
        previewTranslation: CGSize = .zero,
        magnification: CGFloat = 1.0,
        previewSize: CGSize,
        photoSize: CGSize?,
        canvasSize: CGSize
    ) -> RideSharePhotoTransform {
        let safeBaseScale = clampedScale(base.scale)
        let safeMag = (magnification.isFinite && magnification > 0) ? magnification : 1.0
        let targetScale = clampedScale(safeBaseScale * safeMag)
        let scaleRatio = targetScale / safeBaseScale

        let canvasDelta = canvasTranslation(
            fromPreviewTranslation: previewTranslation,
            previewSize: previewSize,
            canvasSize: canvasSize
        )

        let baseOffsetX = base.offset.width.isFinite ? base.offset.width : 0
        let baseOffsetY = base.offset.height.isFinite ? base.offset.height : 0
        let rawOffset = CGSize(
            width: baseOffsetX * scaleRatio + canvasDelta.width,
            height: baseOffsetY * scaleRatio + canvasDelta.height
        )

        return clampedTransform(
            scale: targetScale,
            offset: rawOffset,
            photoSize: photoSize,
            canvasSize: canvasSize
        )
    }

    /// 拖拽先于双指缩放结束时，仅将已结束的拖拽位移折算并烘焙至基底变换（不烘焙仍在进行的缩放倍率），
    /// 保证在后续仍活跃的缩放手势下零视觉跳变、零二次叠加，且最终落位仍受合法夹逼边界约束。
    static func bakingCompletedDrag(
        base: RideSharePhotoTransform,
        previewTranslation: CGSize,
        activeMagnification: CGFloat,
        previewSize: CGSize,
        photoSize: CGSize?,
        canvasSize: CGSize
    ) -> RideSharePhotoTransform {
        let safeBaseScale = clampedScale(base.scale)
        let safeMag = (activeMagnification.isFinite && activeMagnification > 0) ? activeMagnification : 1.0
        let activeTargetScale = clampedScale(safeBaseScale * safeMag)
        let scaleRatio = activeTargetScale / safeBaseScale
        let currentLive = applyingInteraction(
            base: base,
            previewTranslation: previewTranslation,
            magnification: safeMag,
            previewSize: previewSize,
            photoSize: photoSize,
            canvasSize: canvasSize
        )
        return RideSharePhotoTransform(
            scale: safeBaseScale,
            offset: CGSize(
                width: currentLive.offset.width / scaleRatio,
                height: currentLive.offset.height / scaleRatio
            )
        )
    }

    /// 双指缩放先于拖拽结束时，仅烘焙已结束的缩放倍率到基底变换（不烘焙仍在进行的拖拽位移），
    /// 保证松手瞬间与后续拖拽连续零跳变、零二次叠加。
    static func bakingCompletedMagnification(
        base: RideSharePhotoTransform,
        magnification: CGFloat,
        previewSize: CGSize,
        photoSize: CGSize?,
        canvasSize: CGSize
    ) -> RideSharePhotoTransform {
        applyingInteraction(
            base: base,
            previewTranslation: .zero,
            magnification: magnification,
            previewSize: previewSize,
            photoSize: photoSize,
            canvasSize: canvasSize
        )
    }
}

// MARK: - 照片安全解码、方向归一化与降采样（防 48MP OOM）

/// 后台安全照片解码与降采样工具（最长边严格 `<= 2400px`，EXIF 方向统一归一化为 `.up`）。
nonisolated enum RideSharePhotoDownsampler: Sendable {
    static let defaultMaxPixelDimension: CGFloat = 2_400

    /// 直接通过 ImageIO 缩略图管线在后台降采样解码，避免 48MP 原图全尺寸解压引发内存峰值 OOM。
    static func decodeAndNormalize(
        from data: Data,
        maxPixelDimension: CGFloat = defaultMaxPixelDimension
    ) -> UIImage? {
        guard !data.isEmpty else { return nil }
        let safeMax = max(1, floor(maxPixelDimension.isFinite ? maxPixelDimension : defaultMaxPixelDimension))

        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            var targetMaxPixel = Int(safeMax)
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let rawW = props[kCGImagePropertyPixelWidth] as? CGFloat,
               let rawH = props[kCGImagePropertyPixelHeight] as? CGFloat,
               rawW > 0, rawH > 0 {
                let sourceLongest = Int(ceil(max(rawW, rawH)))
                if sourceLongest > 0 {
                    targetMaxPixel = min(targetMaxPixel, sourceLongest)
                }
            }

            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, targetMaxPixel),
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
                let decoded = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
                if max(cgImage.width, cgImage.height) <= Int(safeMax) {
                    return decoded.preparingForDisplay() ?? decoded
                }
                return downsampleAndNormalize(decoded, maxPixelDimension: safeMax)
            }
        }

        // 回落常规 UIImage 解码并执行安全降采样与方向归一化
        guard let fallback = UIImage(data: data) else { return nil }
        return downsampleAndNormalize(fallback, maxPixelDimension: safeMax)
    }

    /// 将任意内存 `UIImage` 按最长边 `<= maxPixelDimension` 等比降采样并烘焙 EXIF 方向至 `.up`（`scale == 1.0`）。
    static func downsampleAndNormalize(
        _ image: UIImage,
        maxPixelDimension: CGFloat = defaultMaxPixelDimension
    ) -> UIImage {
        let safeMax = max(1, floor(maxPixelDimension.isFinite ? maxPixelDimension : defaultMaxPixelDimension))
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longestEdge = max(pixelWidth, pixelHeight)

        guard pixelWidth.isFinite, pixelHeight.isFinite, longestEdge > 0 else {
            return image
        }

        let needsDownsample = longestEdge > safeMax
        let needsOrientationFix = image.imageOrientation != .up || abs(image.scale - 1.0) > 1e-4

        if !needsDownsample && !needsOrientationFix {
            return image
        }

        let scaleFactor = needsDownsample ? (safeMax / longestEdge) : 1.0
        let targetWidth = min(safeMax, max(1, (pixelWidth * scaleFactor).rounded()))
        let targetHeight = min(safeMax, max(1, (pixelHeight * scaleFactor).rounded()))
        let targetSize = CGSize(width: targetWidth, height: targetHeight)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let normalized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return normalized.preparingForDisplay() ?? normalized
    }
}

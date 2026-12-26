//
//  RideDesignSystem.swift
//  VeloPro
//

import CoreLocation
import Foundation
import SwiftUI
import UIKit

/// VeloPro 全局设计色彩系统（静默苹果画布 × 鲜活遥测色板）。
enum VeloPalette {
    private static func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1.0) -> UIColor {
        UIColor(red: red / 255.0, green: green / 255.0, blue: blue / 255.0, alpha: alpha)
    }

    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    private static func adaptiveRGB(
        light: (CGFloat, CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat, CGFloat)
    ) -> Color {
        adaptive(
            light: rgb(light.0, light.1, light.2, light.3),
            dark: rgb(dark.0, dark.1, dark.2, dark.3)
        )
    }

    /// 纯黑白高反差主色（浅色 `#111111` / 深色 `#FFFFFF`）。
    static let brandAccent = adaptiveRGB(light: (17, 17, 17, 1), dark: (255, 255, 255, 1))
    static let accent = brandAccent

    /// 主色按钮与高反差选中胶囊内的反色文本（浅色 `#FFFFFF` / 深色 `#000000`）。
    static let accentForeground = adaptiveRGB(light: (255, 255, 255, 1), dark: (0, 0, 0, 1))

    /// 主运动蓝 / Apple 原生蓝（浅 `#007AFF` / 深 `#0A84FF`，用于地图路线、核心操作按钮、分段进度与主力齿比）。
    static let athleticBlue = adaptiveRGB(light: (0, 122, 255, 1), dark: (10, 132, 255, 1))
    static let mapRouteBlue = athleticBlue

    /// 运动活力绿（浅 `#18A957` / 深 `#30D158`，用于 14 天活跃节奏柱、继续骑行、正向提升对比与连接就绪态）。
    static let athleticGreen = adaptiveRGB(light: (24, 169, 87, 1), dark: (48, 209, 88, 1))
    static let statusGreen = athleticGreen

    /// 主文字色（浅色高级深炭黑 `#1C1C1E` / 深色纯白 `#FFFFFF`）。
    static let primaryText = adaptiveRGB(light: (28, 28, 30, 1), dark: (255, 255, 255, 1))

    /// 次级文字色（Apple 原生 `secondaryLabel`）。
    static let secondaryText = Color(uiColor: .secondaryLabel)

    /// 自适应主画布背景（浅色原生冷灰白 `#F2F2F7` / 深色纯正 OLED 黑 `#000000`）。
    static let canvasBackground = adaptiveRGB(light: (242, 242, 247, 1), dark: (0, 0, 0, 1))
    static let canvas = canvasBackground
    static let groupedBackground = canvasBackground
    static let detailCanvas = canvasBackground

    /// 统一卡片与内容面底色（浅色 `#FFFFFF` / 深色 `#1C1C1E`）。
    static let cardSurface = adaptiveRGB(light: (255, 255, 255, 1), dark: (28, 28, 30, 1))
    static let cardBackground = cardSurface
    static let floatingCard = cardSurface
    static let quickPanelSurface = cardSurface
    static let mapControlFill = cardSurface
    static let detailCardBackground = cardSurface

    /// 次级内容面（浅色原生灰 `#E5E5EA` / 深色 `#2C2C2E`）。
    static let secondarySurface = adaptiveRGB(light: (229, 229, 234, 1), dark: (44, 44, 46, 1))
    static let surface = secondarySurface
    static let secondaryControlFill = secondarySurface
    static let detailInnerSurface = secondarySurface

    /// 暂停态“长按结束”深色圆形按钮底色。
    static let darkActionButton = adaptiveRGB(light: (17, 17, 17, 1), dark: (44, 44, 46, 1))

    /// 地图悬浮控件的轻微阴影。
    static let softShadow = adaptive(
        light: .black.withAlphaComponent(0.08),
        dark: .black.withAlphaComponent(0.45)
    )

    /// 地图悬浮方格的柔和轻环境影。
    static let ambientCardShadow = adaptive(
        light: .black.withAlphaComponent(0.08),
        dark: .black.withAlphaComponent(0.42)
    )

    /// 常规分组卡片的极轻环境影（浅色 `opacity 0.03` / 深色透明）。
    static let cardAmbientShadow = adaptive(
        light: .black.withAlphaComponent(0.03),
        dark: .clear
    )

    /// 地图悬浮圆形按钮 0.5pt 极淡分割边框。
    static let mapControlHighlightBorder = adaptive(
        light: .black.withAlphaComponent(0.08),
        dark: .white.withAlphaComponent(0.16)
    )

    /// Apple 原生 0.5pt 系统分割线。
    static let hairline = Color(uiColor: .separator)

    /// 14 天骑行节奏微条无骑行日静谧圆点色。
    static let rhythmInactiveDot = Color(uiColor: .quaternaryLabel)

    /// 状态警示黄（暂停 / 低电 / 弱信号警示）。
    static let statusAmber = adaptiveRGB(light: (196, 138, 0, 1), dark: (255, 214, 10, 1))
    /// 高对比暂停亮黄（`#FFD000`，配合纯黑字/条用于暂停态徽标与指示）。
    static let pausedYellow = Color(red: 1.0, green: 208.0 / 255.0, blue: 0.0)
    /// 原生系统红（删除 / 结束 / 危险状态）。
    static let destructiveRed = Color(uiColor: .systemRed)

    /// 面积图山影轮廓与网格参考线。
    static let stravaElevationSilhouette = adaptiveRGB(light: (229, 229, 234, 1), dark: (44, 44, 46, 1))
    static let chartGridLine = Color(uiColor: .separator)

    /// Apple Health 心率珊瑚红（浅 `#FF2D55` / 深 `#FF375F`）。
    static let semanticHeartRate = adaptiveRGB(light: (255, 45, 85, 1), dark: (255, 55, 95, 1))
    /// 踏频语义色（对齐运动活力绿）。
    static let semanticCadence = athleticGreen

    /// 面积图 5 通道鲜活遥测色（速度电光蓝 / 心率珊瑚红 / 功率苹果靛蓝 / 踏频湖水青 / 海拔山岚蓝灰）。
    static let chartSpeedFill = athleticBlue
    static let chartHeartRateFill = semanticHeartRate
    static let chartPowerFill = adaptiveRGB(light: (88, 86, 214, 1), dark: (125, 122, 255, 1))
    static let chartCadenceFill = adaptiveRGB(light: (0, 168, 181, 1), dark: (64, 203, 224, 1))
    static let chartElevationFill = adaptiveRGB(light: (110, 127, 145, 1), dark: (142, 159, 173, 1))

    /// 生理强度 4 色阶（恢复冰蓝 / 有氧运动绿 / 节奏琥珀 / 无氧阈值珊瑚红）。
    static let intensityRecovery = adaptiveRGB(light: (90, 200, 250, 1), dark: (100, 210, 255, 1))
    static let intensityAerobic = athleticGreen
    static let intensityTempo = adaptiveRGB(light: (255, 149, 0, 1), dark: (255, 159, 10, 1))
    static let intensityAnaerobic = semanticHeartRate

    /// WCAG AA 琥珀文字色（浅色 `#9A5D00`，白底 5.3:1 / 浅胶囊底 ≥4.7:1；深色 `#FF9F0A`），专用于文字与徽标文案。
    static let amberText = adaptiveRGB(light: (154, 93, 0, 1), dark: (255, 159, 10, 1))

    /// 踏频效率 3 段湖水青阶梯（<70 淡雾青灰 / 70–95 活力湖水青 / >95 亮电光蓝）。
    static let cadenceLowMist = adaptiveRGB(light: (126, 168, 176, 1), dark: (84, 122, 130, 1))
    static let cadenceEfficientTeal = chartCadenceFill
    static let cadenceHighBlue = athleticBlue

    /// 苹果五色自适应心率区间（供 `心率区间` 与 `骑行分析` 彩条共用，彻底统一）。
    static func heartRateZoneColor(_ zone: HeartRateZone) -> Color {
        switch zone {
        case .z1: adaptiveRGB(light: (29, 112, 214, 1), dark: (56, 152, 255, 1))
        case .z2: adaptiveRGB(light: (14, 155, 146, 1), dark: (64, 212, 200, 1))
        case .z3: adaptiveRGB(light: (116, 163, 0, 1), dark: (201, 232, 56, 1))
        case .z4: adaptiveRGB(light: (217, 119, 6, 1), dark: (255, 159, 10, 1))
        case .z5: adaptiveRGB(light: (217, 32, 74, 1), dark: (255, 55, 95, 1))
        }
    }
}

/// VeloPro 唯一排版字阶数据源：
/// - 静态回顾页面（活动/详情/结算/海报）使用 `Figtree` + 同字重 `PingFang SC` 比例数字级联；
/// - 实时仪表与灵动岛（`liveTimerMetric`）使用 Apple 原生 `SF Pro` 光学等宽体系。
enum VeloTypography {
    static let pageTitleTracking: CGFloat = -0.3

    /// 第 1 级：页面主标题（`26–28pt Semibold`，搭配 `-0.3pt` 字距）。
    static func pageTitle(size: CGFloat = 26, weight: VeloFontWeight = .semibold) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    /// 第 2 级：区块标题（`17–18pt Semibold`）。
    static func sectionTitle(size: CGFloat = 18, weight: VeloFontWeight = .semibold) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    /// 第 3 级：总览/头卡核心大数字（`22–24pt Semibold`，比例数字）。
    static func heroMetric(size: CGFloat = 24, weight: VeloFontWeight = .semibold) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    /// 第 4 级：列表/次级核心数字（`19–21pt Semibold`，比例数字）。
    static func metric(size: CGFloat = 20, weight: VeloFontWeight = .semibold) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    /// 第 5 级：指标单位文字（`13–14pt Medium`）。
    static func metricUnit(size: CGFloat = 13.5, weight: VeloFontWeight = .medium) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    /// 第 6 级：指标标签 / 正文 / 辅助说明（`12–15pt` `Regular`/`Medium` 自然阶梯）。
    static func metricLabel(size: CGFloat = 12.5, weight: VeloFontWeight = .regular) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    static func body(size: CGFloat = 15, weight: VeloFontWeight = .regular) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    static func caption(size: CGFloat = 12, weight: VeloFontWeight = .regular) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: false)
    }

    /// 专供实时跳动码表、回放胶囊与灵动岛计时：使用 Apple 原生 `SF Pro`（`>=20pt` 自动享有 `SF Pro Display` 光学收紧）+ `.monospacedDigit()`，防每秒跳动横向抖动。
    static func liveTimerMetric(size: CGFloat, weight: VeloFontWeight = .semibold) -> Font {
        .system(size: size, weight: weight.swiftUIFontWeight, design: .default).monospacedDigit()
    }

    /// 通用字阶入口（统一走 `Figtree` + 同字重 `PingFang SC` 级联）。
    static func custom(
        size: CGFloat,
        weight: VeloFontWeight = .regular,
        tabularNumbers: Bool = false
    ) -> Font {
        VeloFontCascade.font(size: size, weight: weight, tabularNumbers: tabularNumbers)
    }

    static func uiFont(
        size: CGFloat,
        weight: VeloFontWeight = .regular,
        tabularNumbers: Bool = false
    ) -> UIFont {
        VeloFontCascade.uiFont(size: size, weight: weight, tabularNumbers: tabularNumbers)
    }
}

extension View {
    /// 页面主标题统一排版修饰（`26–28pt Semibold` + `-0.3pt` 微收字距）。
    func veloPageTitleStyle(size: CGFloat = 26, weight: VeloFontWeight = .semibold) -> some View {
        font(VeloTypography.pageTitle(size: size, weight: weight))
            .tracking(VeloTypography.pageTitleTracking)
    }
}

/// 码表与历史列表数值格式化器。
enum RideMetricsFormatter {
    /// 时长格式化为 `HH:MM:SS`。
    static func duration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }

    /// 紧凑时长：不足 1 小时显示 `MM:SS`，超过 1 小时显示 `H:MM:SS`。
    static func compactDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// Strava 详情页极简移动时长：不足 1 小时显示 `M:SS`（如 `7:22`），满 1 小时显示 `H:MM:SS`（如 `1:07:22`）。
    nonisolated static func detailDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// 将活动动态流移动时长拆分为数值/单位段，供 `VeloMetricValueText` 按基线精排（如 `1h 29m`、`7m 50s`、`45s`）。
    nonisolated static func stravaFeedDurationSegments(_ seconds: TimeInterval) -> [VeloMetricValueText.Segment] {
        let clamped = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            if minutes > 0 {
                return [
                    VeloMetricValueText.Segment("\(hours)", unit: "h"),
                    VeloMetricValueText.Segment("\(minutes)", unit: "m"),
                ]
            }
            return [VeloMetricValueText.Segment("\(hours)", unit: "h")]
        }
        if minutes > 0 {
            return [
                VeloMetricValueText.Segment("\(minutes)", unit: "m"),
                VeloMetricValueText.Segment("\(secs)", unit: "s"),
            ]
        }
        return [VeloMetricValueText.Segment("\(secs)", unit: "s")]
    }

    /// 详情页元信息日期时间文案（如 `2026年11月25日 18:51`）。
    nonisolated static func detailDateTime(
        _ date: Date,
        calendar: Calendar = .current
    ) -> String {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let year = components.year ?? 2026
        let month = components.month ?? 1
        let day = components.day ?? 1
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        return String(format: "%d年%d月%d日 %02d:%02d", year, month, day, hour, minute)
    }

    /// 清洗展示用地名（移除冗余的 `, 中国` / `中国大陆` 等国家后缀，统一 `活动` 页与详情页表达）。
    nonisolated static func cleanedLocationName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        let ignoredRegions: Set<String> = [
            "中国", "中国大陆", "中华人民共和国",
            "china", "china mainland", "mainland china",
        ]
        let separatorSet = CharacterSet(charactersIn: ",，·")
        let parts = trimmed
            .components(separatedBy: separatorSet)
            .compactMap { segment -> String? in
                var text = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                if ignoredRegions.contains(text.lowercased()) {
                    return nil
                }
                for prefix in ["中华人民共和国", "中国大陆", "中国"] where text.hasPrefix(prefix) && text.count > prefix.count {
                    text = String(text.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return text.isEmpty ? nil : text
            }

        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// 速度（m/s -> km/h，一位小数）。
    static func speedKmh(_ metersPerSecond: Double) -> String {
        let kmh = max(0, metersPerSecond.isFinite ? metersPerSecond * 3.6 : 0)
        return String(format: "%.1f", kmh)
    }

    /// 距离（米 -> 公里，两位小数）。
    static func distanceKm(_ meters: Double) -> String {
        let km = max(0, meters.isFinite ? meters / 1000.0 : 0)
        return String(format: "%.2f", km)
    }

    /// 功率（W，取整）。
    static func powerWatts(_ watts: Double) -> String {
        let clamped = max(0, watts.isFinite ? watts : 0)
        return String(Int(clamped.rounded()))
    }

    /// 实时坡度（%）。
    static func gradePercent(_ grade: Double) -> String {
        let safeGrade = grade.isFinite ? grade : 0
        if abs(safeGrade) < 0.05 {
            return "0.0"
        }
        return String(format: "%+.1f", safeGrade)
    }

    /// 海拔爬升（米，取整）。
    static func elevationMeters(_ meters: Double) -> String {
        let clamped = max(0, meters.isFinite ? meters : 0)
        return String(Int(clamped.rounded()))
    }

    /// 活跃千卡（kcal，取整）。
    static func calories(_ kcal: Double) -> String {
        let clamped = max(0, kcal.isFinite ? kcal : 0)
        return String(Int(clamped.rounded()))
    }

    /// 心率（bpm），缺失时返回 `--`。
    static func heartRate(_ bpm: Int?) -> String {
        guard let bpm else { return "--" }
        return String(bpm)
    }

    /// 踏频（RPM），缺失时返回 `--`。
    static func cadence(_ rpm: Int?) -> String {
        guard let rpm else { return "--" }
        return String(max(0, rpm))
    }

    /// 区间时长格式化：先四舍五入到整秒再判断满 1 小时阈值，防止 `3599.6s` 被格式化为 `"60:00"`。
    nonisolated static func zoneDuration(_ seconds: TimeInterval) -> String {
        let roundedSeconds = max(0, Int((seconds.isFinite ? seconds : 0).rounded()))
        if roundedSeconds >= 3600 {
            let hours = roundedSeconds / 3600
            let minutes = (roundedSeconds % 3600) / 60
            let secs = roundedSeconds % 60
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        let minutes = roundedSeconds / 60
        let secs = roundedSeconds % 60
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// 区间时长格式化为 `mm:ss`。
    static func minutesSeconds(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds.rounded() : 0))
        let minutes = clamped / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// 带正负号的净海拔变化（米，取整）。
    static func signedElevationDelta(_ meters: Double) -> String {
        let safe = meters.isFinite ? meters : 0
        let rounded = Int(safe.rounded())
        if rounded == 0 {
            return "0"
        }
        return String(format: "%+d", rounded)
    }

    /// 海拔高度（米，取整，支持负海拔）。
    static func altitudeMeters(_ meters: Double) -> String {
        let safe = meters.isFinite ? meters : 0
        return String(Int(safe.rounded()))
    }

    /// 活动页顶部累计里程（公里，一位小数，带千分位分隔）。
    static func summaryDistanceKm(_ meters: Double) -> String {
        let km = max(0, meters.isFinite ? meters / 1000.0 : 0)
        return km.formatted(.number.precision(.fractionLength(1)).grouping(.automatic))
    }
}

/// 运动精密指标数值排版组件：`Figtree` + `PingFang SC` 同字重级联（静态默认比例数字，仅实时跳动传入 `isLiveTicking: true`），按 `.firstTextBaseline` 紧凑排布。
struct VeloMetricValueText: View {
    nonisolated struct Segment: Sendable, Hashable {
        let value: String
        let unit: String?

        init(_ value: String, unit: String? = nil) {
            self.value = value
            self.unit = unit
        }
    }

    let segments: [Segment]
    let valueFontSize: CGFloat
    let valueWeight: Font.Weight
    let unitFontSize: CGFloat
    let unitWeight: Font.Weight
    let valueColor: Color
    let unitColor: Color
    let unitSpacing: CGFloat
    let segmentSpacing: CGFloat
    let isCondensed: Bool
    let isLiveTicking: Bool

    init(
        value: String,
        unit: String? = nil,
        valueFontSize: CGFloat = 20,
        valueWeight: Font.Weight = .semibold,
        unitFontSize: CGFloat = 13,
        unitWeight: Font.Weight = .medium,
        valueColor: Color = VeloPalette.primaryText,
        unitColor: Color = VeloPalette.secondaryText,
        unitSpacing: CGFloat = 1.5,
        isCondensed: Bool = false,
        isLiveTicking: Bool = false
    ) {
        self.segments = [Segment(value, unit: unit)]
        self.valueFontSize = valueFontSize
        self.valueWeight = valueWeight
        self.unitFontSize = unitFontSize
        self.unitWeight = unitWeight
        self.valueColor = valueColor
        self.unitColor = unitColor
        self.unitSpacing = unitSpacing
        self.segmentSpacing = 3.5
        self.isCondensed = isCondensed
        self.isLiveTicking = isLiveTicking
    }

    init(
        segments: [Segment],
        valueFontSize: CGFloat = 20,
        valueWeight: Font.Weight = .semibold,
        unitFontSize: CGFloat = 13,
        unitWeight: Font.Weight = .medium,
        valueColor: Color = VeloPalette.primaryText,
        unitColor: Color = VeloPalette.secondaryText,
        unitSpacing: CGFloat = 1.5,
        segmentSpacing: CGFloat = 3.5,
        isCondensed: Bool = false,
        isLiveTicking: Bool = false
    ) {
        self.segments = segments
        self.valueFontSize = valueFontSize
        self.valueWeight = valueWeight
        self.unitFontSize = unitFontSize
        self.unitWeight = unitWeight
        self.valueColor = valueColor
        self.unitColor = unitColor
        self.unitSpacing = unitSpacing
        self.segmentSpacing = segmentSpacing
        self.isCondensed = isCondensed
        self.isLiveTicking = isLiveTicking
    }

    var body: some View {
        let resolvedValueWeight = VeloFontWeight(swiftUIWeight: valueWeight)
        let resolvedUnitWeight = VeloFontWeight(swiftUIWeight: unitWeight)

        HStack(alignment: .firstTextBaseline, spacing: segmentSpacing) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                HStack(alignment: .firstTextBaseline, spacing: unitSpacing) {
                    Text(segment.value)
                        .font(
                            isLiveTicking
                                ? VeloTypography.liveTimerMetric(size: valueFontSize, weight: resolvedValueWeight)
                                : VeloTypography.custom(size: valueFontSize, weight: resolvedValueWeight, tabularNumbers: false)
                        )
                        .foregroundStyle(valueColor)

                    if let unit = segment.unit, !unit.isEmpty {
                        Text(unit)
                            .font(
                                isLiveTicking
                                    ? .system(size: unitFontSize, weight: unitWeight, design: .default)
                                    : VeloTypography.metricUnit(size: unitFontSize, weight: resolvedUnitWeight)
                            )
                            .foregroundStyle(unitColor)
                    }
                }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .accessibilityElement(children: .combine)
    }
}

/// 精密运动数值文本组件（静态回顾页使用 `Figtree` 比例数字；实时跳动码表传入 `isLiveTicking: true` 切换至 Apple 原生 `SF Pro` 光学等宽数字）。
struct VeloCondensedValueText: View {
    let text: String
    let size: CGFloat
    var weight: Font.Weight = .semibold
    var tracking: CGFloat = 0
    var color: Color = VeloPalette.primaryText
    var minimumScaleFactor: CGFloat = 0.65
    var isLiveTicking: Bool = false

    var body: some View {
        let resolvedWeight = VeloFontWeight(swiftUIWeight: weight)
        Text(text)
            .font(
                isLiveTicking
                    ? VeloTypography.liveTimerMetric(size: size, weight: resolvedWeight)
                    : VeloTypography.custom(size: size, weight: resolvedWeight, tabularNumbers: false)
            )
            .tracking(tracking)
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(minimumScaleFactor)
    }
}

struct VeloMetricCaptionText: View {
    let text: String
    var size: CGFloat = 13
    var weight: Font.Weight = .regular
    var color: Color = VeloPalette.secondaryText
    var minimumScaleFactor: CGFloat = 0.85
    var useSystemFont: Bool = false

    var body: some View {
        Text(text)
            .font(
                useSystemFont
                    ? .system(size: size, weight: weight, design: .default)
                    : VeloTypography.metricLabel(size: size, weight: VeloFontWeight(swiftUIWeight: weight))
            )
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(minimumScaleFactor)
    }
}

struct VeloLabeledMetricBlock: View {
    enum LayoutOrder {
        case labelAboveValue
        case valueAboveLabel
    }

    let label: String
    let value: String
    var unit: String? = nil
    var order: LayoutOrder = .labelAboveValue
    var alignment: HorizontalAlignment = .leading
    var valueSize: CGFloat = 24
    var valueWeight: Font.Weight = .semibold
    var valueTracking: CGFloat = 0
    var unitSize: CGFloat = 13.5
    var labelSize: CGFloat = 12.5
    var labelWeight: Font.Weight = .medium
    var valueColor: Color? = nil
    var labelColor: Color = VeloPalette.secondaryText
    var placeholderDimOpacity: Double = 0.60
    var leadingDotColor: Color? = nil
    var leadingDotSize: CGFloat = 6
    var isLiveTicking: Bool = false

    private var resolvedValueColor: Color {
        if let valueColor {
            return valueColor
        }
        return value == "--"
            ? VeloPalette.secondaryText.opacity(placeholderDimOpacity)
            : VeloPalette.primaryText
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 5) {
            if order == .labelAboveValue {
                labelView
                valueRow
            } else {
                valueRow
                labelView
            }
        }
        .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .center)
    }

    private var labelView: some View {
        VeloMetricCaptionText(
            text: label,
            size: labelSize,
            weight: labelWeight,
            color: labelColor,
            useSystemFont: isLiveTicking
        )
    }

    private var valueRow: some View {
        HStack(
            alignment: leadingDotColor != nil ? .center : .firstTextBaseline,
            spacing: leadingDotColor != nil ? 6 : 3.5
        ) {
            if let leadingDotColor {
                Circle()
                    .fill(leadingDotColor)
                    .frame(width: leadingDotSize, height: leadingDotSize)
            }

            VeloCondensedValueText(
                text: value,
                size: valueSize,
                weight: valueWeight,
                tracking: valueTracking,
                color: resolvedValueColor,
                minimumScaleFactor: 0.65,
                isLiveTicking: isLiveTicking
            )

            if let unit {
                Text(unit)
                    .font(
                        isLiveTicking
                            ? .system(size: unitSize, weight: .medium, design: .default)
                            : VeloTypography.metricUnit(size: unitSize, weight: .medium)
                    )
                    .foregroundStyle(VeloPalette.secondaryText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

/// 0.5pt 极细分割线组件。
struct HairlineDivider: View {
    enum Axis {
        case horizontal
        case vertical
    }

    let axis: Axis

    var body: some View {
        switch axis {
        case .horizontal:
            Rectangle()
                .fill(VeloPalette.hairline)
                .frame(height: 0.5)
        case .vertical:
            Rectangle()
                .fill(VeloPalette.hairline)
                .frame(width: 0.5)
        }
    }
}

/// 原生系统层卡片修饰器（浅色纯净 `#FFFFFF` + 轻阴影；深色纯净 `#1C1C1E` 原生成层，零金属渐变描边）。
struct VeloCardChromeModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    let cornerRadius: CGFloat
    let isFloatingOverMap: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadowColor: Color = if isFloatingOverMap {
            VeloPalette.ambientCardShadow
        } else {
            VeloPalette.cardAmbientShadow
        }
        let shadowRadius: CGFloat = isFloatingOverMap ? 18 : 8
        let shadowY: CGFloat = isFloatingOverMap ? 6 : 2

        content
            .background {
                if colorScheme == .light || isFloatingOverMap {
                    shape
                        .fill(VeloPalette.cardSurface)
                        .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowY)
                } else {
                    shape
                        .fill(VeloPalette.cardSurface)
                }
            }
    }
}

extension View {
    func veloCardChrome(
        cornerRadius: CGFloat = 20,
        isFloatingOverMap: Bool = false
    ) -> some View {
        modifier(
            VeloCardChromeModifier(
                cornerRadius: cornerRadius,
                isFloatingOverMap: isFloatingOverMap
            )
        )
    }
}

/// 精密物理按钮微按阻尼反馈样式：按下轻微缩放（默认 `0.95`）+ 短促克制弹簧回弹，增强实体触按感。
struct VeloTactilePressButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.95
    var pressedOpacity: Double = 0.92

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(
                .spring(response: 0.22, dampingFraction: 0.72),
                value: configuration.isPressed
            )
    }
}

extension ButtonStyle where Self == VeloTactilePressButtonStyle {
    static var veloTactilePress: VeloTactilePressButtonStyle {
        VeloTactilePressButtonStyle()
    }

    static func veloTactilePress(
        scale: CGFloat = 0.95,
        opacity: Double = 0.92
    ) -> VeloTactilePressButtonStyle {
        VeloTactilePressButtonStyle(pressedScale: scale, pressedOpacity: opacity)
    }
}

/// 统一圆角卡片容器（浅色 `#FFFFFF` / 深色 `#1C1C1E`，默认 `16pt` 原生连续圆角）。
struct RideDetailCard<Content: View>: View {
    let innerPadding: CGFloat
    let cornerRadius: CGFloat
    let content: Content

    init(
        innerPadding: CGFloat = 16,
        cornerRadius: CGFloat = 16,
        @ViewBuilder content: () -> Content
    ) {
        self.innerPadding = innerPadding
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(innerPadding)
            .veloCardChrome(cornerRadius: cornerRadius)
    }
}

/// 精简表单/卡片分组标题（标准级联次级灰，无多余字距装饰）。
struct VeloSectionEyebrow: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(VeloTypography.metricLabel(size: 13.5, weight: .medium))
            .foregroundStyle(VeloPalette.secondaryText)
            .padding(.horizontal, 4)
    }
}

/// 统一区块外标题（`18pt` Semibold，置于各自圆角卡片上方左对齐）。
struct RideDetailSectionHeader<Trailing: View>: View {
    let title: String
    let trailing: Trailing

    init(
        _ title: String,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(VeloTypography.sectionTitle())
                .foregroundStyle(VeloPalette.primaryText)
                .lineLimit(1)

            trailing
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension RideDetailSectionHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.title = title
        self.trailing = EmptyView()
    }
}

/// 全屏展开/收起斜向双箭头图标（与参考图 `↗↙` / `↙↗` 方向完全一致）。
struct DiagonalResizeGlyph: View {
    enum Mode {
        case expand
        case collapse
    }

    let mode: Mode
    var size: CGFloat = 17

    var body: some View {
        Image(systemName: mode == .expand ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
            .font(.system(size: size, weight: .semibold))
            .scaleEffect(x: -1, y: 1)
    }
}

/// 圆形防误触长按进度按钮（带外圈平滑环形进度，用于“长按结束”与“长按解锁”）。
struct CircularLongPressHoldButton: View {
    let label: String
    let systemImage: String
    let duration: TimeInterval
    let diameter: CGFloat
    let fillColor: Color
    let iconColor: Color
    let ringColor: Color
    let labelColor: Color
    let action: () -> Void

    @State private var progress: Double = 0
    @State private var isPressing = false
    @State private var didTrigger = false
    @State private var holdTask: Task<Void, Never>?
    @GestureState private var isGestureActive = false

    init(
        label: String,
        systemImage: String,
        duration: TimeInterval = 1.1,
        diameter: CGFloat = 72,
        fillColor: Color,
        iconColor: Color = .white,
        ringColor: Color = VeloPalette.brandAccent,
        labelColor: Color = .primary,
        action: @escaping () -> Void
    ) {
        self.label = label
        self.systemImage = systemImage
        self.duration = duration
        self.diameter = diameter
        self.fillColor = fillColor
        self.iconColor = iconColor
        self.ringColor = ringColor
        self.labelColor = labelColor
        self.action = action
    }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .stroke(ringColor.opacity(isPressing ? 0.20 : 0.0), lineWidth: 4.5)
                    .frame(width: diameter + 10, height: diameter + 10)

                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(
                        ringColor,
                        style: StrokeStyle(lineWidth: 4.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .frame(width: diameter + 10, height: diameter + 10)

                Circle()
                    .fill(fillColor)
                    .frame(width: diameter, height: diameter)
                    .overlay {
                        Image(systemName: systemImage)
                            .font(.system(size: diameter * 0.30, weight: .bold))
                            .foregroundStyle(iconColor)
                    }
                    .scaleEffect(isPressing ? 0.94 : 1.0)
                    .animation(.easeOut(duration: 0.14), value: isPressing)
            }
            .frame(width: diameter + 14, height: diameter + 14)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isGestureActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { value in
                        let hitSize = diameter + 40
                        let center = CGPoint(x: (diameter + 14) * 0.5, y: (diameter + 14) * 0.5)
                        let dx = value.location.x - center.x
                        let dy = value.location.y - center.y
                        let distance = hypot(dx, dy)
                        if distance <= hitSize * 0.5 {
                            if !isPressing && !didTrigger {
                                beginHold()
                            }
                        } else {
                            cancelHold()
                        }
                    }
                    .onEnded { _ in
                        cancelHold()
                        didTrigger = false
                    }
            )

            Text(label)
                .font(.system(size: 13, weight: .semibold, design: .default))
                .foregroundStyle(labelColor)
                .lineLimit(1)
        }
        .onChange(of: isGestureActive) { _, active in
            if !active {
                cancelHold()
                didTrigger = false
            }
        }
        .onDisappear {
            cancelHold()
            didTrigger = false
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityHint("轻点两下以执行\(label)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            cancelHold()
            didTrigger = false
            HapticFeedback.success()
            action()
        }
    }

    private func beginHold() {
        isPressing = true
        didTrigger = false
        progress = 0

        HapticFeedback.light()

        let startDate = Date()
        let holdDuration = max(0.2, duration)

        holdTask?.cancel()
        holdTask = Task { @MainActor in
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(startDate)
                let nextProgress = min(1.0, elapsed / holdDuration)
                progress = nextProgress

                if nextProgress >= 1.0 {
                    didTrigger = true
                    isPressing = false
                    HapticFeedback.success()
                    action()
                    progress = 0
                    return
                }

                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func cancelHold() {
        holdTask?.cancel()
        holdTask = nil
        isPressing = false
        if progress != 0 {
            withAnimation(.easeOut(duration: 0.14)) {
                progress = 0
            }
        }
    }
}

// MARK: - 轨迹显示层轻度平滑算法（纯逻辑，不修改原始存储数据）

/// 地图与路线缩略图显示层轻度平滑算法（严格保留起终点，消除 GPS 折线生硬锯齿拐角）。
nonisolated enum RouteSmoothing {
    /// 对显示坐标序列进行 1 轮轻度 3 点加权移动平滑（严格保留首尾端点）。
    /// - Parameter coordinates: 输入的原始 GCJ-02 / 投影显示坐标数组。
    /// - Returns: 平滑后的显示坐标数组。点数 < 3 时原样返回。
    static func smooth(_ coordinates: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard coordinates.count >= 3 else { return coordinates }
        var smoothed = coordinates
        // 保持起终点 coordinates[0] 与 coordinates[count - 1] 严格不动
        for i in 1..<(coordinates.count - 1) {
            let prev = coordinates[i - 1]
            let curr = coordinates[i]
            let next = coordinates[i + 1]
            let lat = prev.latitude * 0.25 + curr.latitude * 0.50 + next.latitude * 0.25
            let lon = prev.longitude * 0.25 + curr.longitude * 0.50 + next.longitude * 0.25
            smoothed[i] = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        return smoothed
    }
}

// MARK: - 共享地图顶部渐隐遮罩与悬浮圆形控件样式

/// 地图顶部状态栏防撞车极轻柔渐隐遮罩（约 64pt，不拦截交互）。
struct MapTopStatusBarScrim: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let baseColor = colorScheme == .dark ? Color.black : Color.white
        let peakOpacity = colorScheme == .dark ? 0.65 : 0.75

        VStack(spacing: 0) {
            LinearGradient(
                stops: [
                    .init(color: baseColor.opacity(peakOpacity), location: 0.0),
                    .init(color: baseColor.opacity(peakOpacity * 0.52), location: 0.55),
                    .init(color: baseColor.opacity(0.0), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 64)

            Spacer(minLength: 0)
        }
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}

/// 地图悬浮圆形/胶囊控制面统一装饰（支持常规微边框与高亮激活边框）。
struct VeloFloatingMapControlModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let fillColor: Color
    let borderColor: Color
    let borderWidth: CGFloat
    let shadowColor: Color
    let shadowRadius: CGFloat
    let shadowY: CGFloat

    func body(content: Content) -> some View {
        content
            .background(fillColor, in: shape)
            .overlay {
                shape.strokeBorder(borderColor, lineWidth: borderWidth)
            }
            .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowY)
    }
}

extension View {
    func veloFloatingMapCircle(
        diameter: CGFloat,
        fillColor: Color = VeloPalette.mapControlFill,
        borderColor: Color = VeloPalette.mapControlHighlightBorder,
        borderWidth: CGFloat = 0.5,
        shadowColor: Color = VeloPalette.softShadow,
        shadowRadius: CGFloat = 10,
        shadowY: CGFloat = 3
    ) -> some View {
        frame(width: diameter, height: diameter)
            .modifier(
                VeloFloatingMapControlModifier(
                    shape: Circle(),
                    fillColor: fillColor,
                    borderColor: borderColor,
                    borderWidth: borderWidth,
                    shadowColor: shadowColor,
                    shadowRadius: shadowRadius,
                    shadowY: shadowY
                )
            )
    }

    func veloFloatingMapCapsule(
        fillColor: Color = VeloPalette.mapControlFill,
        borderColor: Color = VeloPalette.mapControlHighlightBorder,
        shadowColor: Color = VeloPalette.softShadow
    ) -> some View {
        modifier(
            VeloFloatingMapControlModifier(
                shape: Capsule(),
                fillColor: fillColor,
                borderColor: borderColor,
                borderWidth: 0.5,
                shadowColor: shadowColor,
                shadowRadius: 10,
                shadowY: 3
            )
        )
    }

    /// 原生毛玻璃悬浮容器（供地图悬浮控件复用 Apple 原生通透玻璃质感）。
    func veloFloatingGlass<S: InsettableShape>(
        in shape: S,
        material: Material = .regularMaterial,
        shadowColor: Color = VeloPalette.softShadow,
        shadowRadius: CGFloat = 10,
        shadowY: CGFloat = 3
    ) -> some View {
        modifier(
            VeloFloatingGlassModifier(
                shape: shape,
                material: material,
                shadowColor: shadowColor,
                shadowRadius: shadowRadius,
                shadowY: shadowY
            )
        )
    }

    func veloFloatingGlassCircle(
        diameter: CGFloat,
        material: Material = .regularMaterial
    ) -> some View {
        frame(width: diameter, height: diameter)
            .veloFloatingGlass(in: Circle(), material: material)
    }

    func veloFloatingGlassCapsule(
        material: Material = .regularMaterial
    ) -> some View {
        veloFloatingGlass(in: Capsule(), material: material)
    }
}

/// Apple 原生通透毛玻璃悬浮修饰器（`.regularMaterial` / `.ultraThinMaterial` + 0.5pt 系统分隔细边 + 轻环境影）。
struct VeloFloatingGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let material: Material
    let shadowColor: Color
    let shadowRadius: CGFloat
    let shadowY: CGFloat

    func body(content: Content) -> some View {
        content
            .background(material, in: shape)
            .overlay {
                shape.strokeBorder(VeloPalette.hairline.opacity(0.35), lineWidth: 0.5)
            }
            .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowY)
    }
}

// MARK: - 通用系统文件分享面板（GPX 导出与海报工坊共用）

/// 统一封装 `UIActivityViewController`，用于分享本地导出文件（GPX 轨迹 / PNG 海报等）。
struct ActivityShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

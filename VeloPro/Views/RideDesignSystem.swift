//
//  RideDesignSystem.swift
//  VeloPro
//

import CoreLocation
import Foundation
import SwiftUI
import UIKit

/// VeloPro 专属材质色板与视觉常量（温润石膏纸白 / 哑光碳黑精密硬件，零 Emoji、零霓虹渐变）。
enum VeloPalette {
    /// 标志性骑行橙 `#FC4C02`（全 App 唯一品牌核心点睛色）。
    static let cyclingOrange = Color(red: 252.0 / 255.0, green: 76.0 / 255.0, blue: 2.0 / 255.0)

    /// 主文字色（浅色深沉墨黑 `#111111` / 深色精密亮白 `#F5F5F7`）。
    static let primaryText = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 245.0 / 255.0, green: 245.0 / 255.0, blue: 247.0 / 255.0, alpha: 1.0)
            : UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1.0)
    })

    /// 次级文字色（浅色温润中性灰 `#6B6A66` / 深色石墨银灰 `#94949B`）。
    static let secondaryText = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 148.0 / 255.0, green: 148.0 / 255.0, blue: 155.0 / 255.0, alpha: 1.0)
            : UIColor(red: 107.0 / 255.0, green: 106.0 / 255.0, blue: 102.0 / 255.0, alpha: 1.0)
    })

    /// 自适应主画布背景（浅色温润石膏纸白 `#F4F3EE` / 深色哑光碳黑 `#0B0B0D`）。
    static let canvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0)
            : UIColor(red: 244.0 / 255.0, green: 243.0 / 255.0, blue: 238.0 / 255.0, alpha: 1.0)
    })

    /// 自适应分组列表画布底色（浅色温润石膏纸白 `#F4F3EE` / 深色哑光碳黑 `#0B0B0D`）。
    static let groupedBackground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0)
            : UIColor(red: 244.0 / 255.0, green: 243.0 / 255.0, blue: 238.0 / 255.0, alpha: 1.0)
    })

    /// 分组列表内卡片底色（浅色纯净 `#FFFFFF` / 深色精密石墨灰 `#16161A`）。
    static let cardBackground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : .white
    })

    /// 自适应次级面板底色（浅色温润浅石膏 `#EAE8E1` / 深色 `#1E1E24`）。
    static let surface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 30.0 / 255.0, green: 30.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
            : UIColor(red: 234.0 / 255.0, green: 232.0 / 255.0, blue: 225.0 / 255.0, alpha: 1.0)
    })

    /// 悬浮白色卡片与底部浮层表面（浅色纯净 `#FFFFFF` / 深色精密石墨灰 `#16161A`）。
    static let floatingCard = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : .white
    })

    /// 操控底座内快捷设置分组底色（浅色纯净 `#FFFFFF` / 深色精密石墨灰 `#16161A`）。
    static let quickPanelSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : .white
    })

    /// 底部次级圆形按钮柔和填充（浅色温润浅灰 `#E7E5DE` / 深色 `#1E1E24`）。
    static let secondaryControlFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 30.0 / 255.0, green: 30.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
            : UIColor(red: 231.0 / 255.0, green: 229.0 / 255.0, blue: 222.0 / 255.0, alpha: 1.0)
    })

    /// 骑行车型按钮浅橙底色。
    static let orangeTintSurface = cyclingOrange.opacity(0.14)

    /// 暂停态“长按结束”深色圆形按钮底色。
    static let darkActionButton = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 38.0 / 255.0, green: 38.0 / 255.0, blue: 44.0 / 255.0, alpha: 1.0)
            : UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1.0)
    })

    /// 地图悬浮控件的轻微阴影。
    static let softShadow = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.black.withAlphaComponent(0.45)
            : UIColor.black.withAlphaComponent(0.09)
    })

    /// 地图悬浮“骑行”方格的柔和轻环境影。
    static let ambientCardShadow = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.black.withAlphaComponent(0.42)
            : UIColor.black.withAlphaComponent(0.08)
    })

    /// 常规分组卡片的极轻环境影（浅色 `opacity 0.04` / 深色透明）。
    static let cardAmbientShadow = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? .clear
            : UIColor.black.withAlphaComponent(0.04)
    })

    /// 地图悬浮“骑行”方格的极细边框。
    static let floatingCardBorder = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.10)
            : UIColor.black.withAlphaComponent(0.05)
    })

    /// 地图右侧悬浮圆形按钮底色（浅色纯白 / 深色精密石墨灰 `#16161A`）。
    static let mapControlFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : .white
    })

    /// 地图悬浮圆形按钮 0.5pt 极淡亮边。
    static let mapControlHighlightBorder = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.14)
            : UIColor.black.withAlphaComponent(0.06)
    })

    /// 极细分割线（浅色柔和墨线 / 深色哑光细边线）。
    static let hairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.11)
            : UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 0.08)
    })

    /// 8pt 通栏区块浅灰分隔带（浅色 `#EAE8E1` / 深色 `#16161A`）。
    static let sectionDividerBand = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : UIColor(red: 234.0 / 255.0, green: 232.0 / 255.0, blue: 225.0 / 255.0, alpha: 1.0)
    })

    /// 14 天骑行节奏微条无骑行日静谧圆点色。
    static let rhythmInactiveDot = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.16)
            : UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 0.12)
    })

    /// 状态警示琥珀色（GPS 弱信号 / 自动暂停 / 心率断流）。
    static let statusAmber = Color(red: 0.85, green: 0.48, blue: 0.0)
    /// 信号就绪功能绿。
    static let statusGreen = Color(red: 0.14, green: 0.62, blue: 0.30)
    /// 结束/舍弃功能红。
    static let destructiveRed = Color(red: 0.84, green: 0.18, blue: 0.16)

    /// 图表主曲线功能色（速度蓝 / 心率红 / 功率紫 / 坡度绿 / 海拔灰）。
    static let chartSpeed = Color(red: 0.08, green: 0.46, blue: 0.88)
    static let chartHeartRate = Color(red: 0.86, green: 0.16, blue: 0.15)
    static let chartPower = Color(red: 0.55, green: 0.26, blue: 0.84)
    static let chartGrade = Color(red: 0.14, green: 0.62, blue: 0.30)

    /// 实心面积图饱和色规范（心率深红 / 速度经典蓝 / 功率经典紫 / 海拔暖灰 / 地形山影）。
    static let stravaHeartRateFill = Color(red: 206.0 / 255.0, green: 60.0 / 255.0, blue: 60.0 / 255.0)
    static let stravaSpeedFill = Color(red: 45.0 / 255.0, green: 115.0 / 255.0, blue: 199.0 / 255.0)
    static let stravaPowerFill = Color(red: 122.0 / 255.0, green: 70.0 / 255.0, blue: 212.0 / 255.0)
    static let stravaElevationFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 126.0 / 255.0, green: 126.0 / 255.0, blue: 123.0 / 255.0, alpha: 1.0)
            : UIColor(red: 182.0 / 255.0, green: 182.0 / 255.0, blue: 179.0 / 255.0, alpha: 1.0)
    })
    static let stravaElevationSilhouette = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 44.0 / 255.0, green: 44.0 / 255.0, blue: 48.0 / 255.0, alpha: 1.0)
            : UIColor(red: 224.0 / 255.0, green: 222.0 / 255.0, blue: 216.0 / 255.0, alpha: 1.0)
    })
    static let stravaChartGridLine = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.11)
            : UIColor(red: 230.0 / 255.0, green: 228.0 / 255.0, blue: 222.0 / 255.0, alpha: 1.0)
    })
    static let stravaMetricLabel = secondaryText
    static let chartElevationFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.45, alpha: 0.24)
            : UIColor.systemGray3.withAlphaComponent(0.32)
    })
    static let chartElevationStroke = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.65, alpha: 0.48)
            : UIColor.systemGray2.withAlphaComponent(0.55)
    })

    /// 详情页统一画布底色（深色哑光碳黑 `#0B0B0D` / 浅色温润石膏纸白 `#F4F3EE`）。
    static let detailCanvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0)
            : UIColor(red: 244.0 / 255.0, green: 243.0 / 255.0, blue: 238.0 / 255.0, alpha: 1.0)
    })

    /// 详情页统一圆角卡片底色（深色精密石墨灰 `#16161A` / 浅色纯净 `#FFFFFF`）。
    static let detailCardBackground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : .white
    })

    /// 详情页圆角卡片极细柔和描边静态色（浅色 `Color.black.opacity(0.05)` / 深色 `Color.white.opacity(0.08)`）。
    static let detailCardBorder = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor.black.withAlphaComponent(0.05)
    })

    /// 卡片外缘 `0.5pt` 精工描边（深色：顶部 12% 淡出至底部 3% 阳极氧化金属微高光；浅色：极细 5% 柔和暖灰边）。
    static func cardBorderGradient(for colorScheme: ColorScheme) -> LinearGradient {
        if colorScheme == .dark {
            return LinearGradient(
                colors: [
                    Color.white.opacity(0.12),
                    Color.white.opacity(0.03),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [
                Color.black.opacity(0.05),
                Color.black.opacity(0.05),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 详情页卡片内部次级柔和容器底色（深色 `#222228` / 浅色温润浅石膏 `#ECEAE4`）。
    static let detailInnerSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 34.0 / 255.0, green: 34.0 / 255.0, blue: 40.0 / 255.0, alpha: 1.0)
            : UIColor(red: 236.0 / 255.0, green: 234.0 / 255.0, blue: 228.0 / 255.0, alpha: 1.0)
    })

    /// 深浅双色自适应语义调色板（深色鲜活如苹果健身，浅色压深保证白底高对比度）。
    /// 时间语义色：深色 `#FFD60A` / 浅色 `#B57400`。
    static let semanticTime = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 255.0 / 255.0, green: 214.0 / 255.0, blue: 10.0 / 255.0, alpha: 1.0)
            : UIColor(red: 181.0 / 255.0, green: 116.0 / 255.0, blue: 0.0 / 255.0, alpha: 1.0)
    })
    /// 速度语义色：深色 `#38D4D8` / 浅色 `#00789E`。
    static let semanticSpeed = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 56.0 / 255.0, green: 212.0 / 255.0, blue: 216.0 / 255.0, alpha: 1.0)
            : UIColor(red: 0.0 / 255.0, green: 120.0 / 255.0, blue: 158.0 / 255.0, alpha: 1.0)
    })
    /// 心率语义色：深色 `#FF453A` / 浅色 `#D62828`。
    static let semanticHeartRate = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 255.0 / 255.0, green: 69.0 / 255.0, blue: 58.0 / 255.0, alpha: 1.0)
            : UIColor(red: 214.0 / 255.0, green: 40.0 / 255.0, blue: 40.0 / 255.0, alpha: 1.0)
    })
    /// 踏频语义色：深色 `#30D158` / 浅色 `#188A44`（与心率红/速度青蓝/功率紫清晰区分，浅色压深保对比）。
    static let semanticCadence = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0, alpha: 1.0)
            : UIColor(red: 24.0 / 255.0, green: 138.0 / 255.0, blue: 68.0 / 255.0, alpha: 1.0)
    })

    /// 分段表格自适应文字色：
    /// - 深色模式保留苹果健身原味亮黄时间 / 亮青速度 / 鲜红心率；
    /// - 浅色模式时间与平均速度改为利落纯净墨黑 `#111111`，心率收敛为沉稳暗红，消除白底三色花字。
    static let splitTimeText = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 255.0 / 255.0, green: 214.0 / 255.0, blue: 10.0 / 255.0, alpha: 1.0)
            : UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1.0)
    })
    static let splitSpeedText = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 56.0 / 255.0, green: 212.0 / 255.0, blue: 216.0 / 255.0, alpha: 1.0)
            : UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1.0)
    })
    static let splitHeartRateText = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 255.0 / 255.0, green: 69.0 / 255.0, blue: 58.0 / 255.0, alpha: 1.0)
            : UIColor(red: 186.0 / 255.0, green: 36.0 / 255.0, blue: 40.0 / 255.0, alpha: 1.0)
    })

    /// 苹果五色自适应心率区间（供 `心率区间` 与 `骑行分析` 彩条共用，彻底统一）。
    static func heartRateZoneColor(_ zone: HeartRateZone) -> Color {
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            switch zone {
            case .z1:
                // 深色 #3898FF / 浅色 #1D70D6
                return isDark
                    ? UIColor(red: 56.0 / 255.0, green: 152.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 29.0 / 255.0, green: 112.0 / 255.0, blue: 214.0 / 255.0, alpha: 1.0)
            case .z2:
                // 深色 #40D4C8 / 浅色 #0E9B92
                return isDark
                    ? UIColor(red: 64.0 / 255.0, green: 212.0 / 255.0, blue: 200.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 14.0 / 255.0, green: 155.0 / 255.0, blue: 146.0 / 255.0, alpha: 1.0)
            case .z3:
                // 深色 #C9E838 / 浅色 #74A300
                return isDark
                    ? UIColor(red: 201.0 / 255.0, green: 232.0 / 255.0, blue: 56.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 116.0 / 255.0, green: 163.0 / 255.0, blue: 0.0 / 255.0, alpha: 1.0)
            case .z4:
                // 深色 #FF9F0A / 浅色 #D97706
                return isDark
                    ? UIColor(red: 255.0 / 255.0, green: 159.0 / 255.0, blue: 10.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: 1.0)
            case .z5:
                // 深色 #FF375F / 浅色 #D9204A
                return isDark
                    ? UIColor(red: 255.0 / 255.0, green: 55.0 / 255.0, blue: 95.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 217.0 / 255.0, green: 32.0 / 255.0, blue: 74.0 / 255.0, alpha: 1.0)
            }
        })
    }
}

/// 码表与历史列表数值格式化器（所有数值配合 `.monospacedDigit()` 展示）。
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

    /// Strava 活动动态流紧凑移动时长：如 `28m 56s`、`1h 12m`、`45s`。
    nonisolated static func stravaFeedDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.isFinite ? seconds : 0))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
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

    /// 可选功率（W），缺失时返回 `--`。
    static func optionalPowerWatts(_ watts: Double?) -> String {
        guard let watts, watts.isFinite else { return "--" }
        return powerWatts(watts)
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

    /// 活动页顶部累计爬升（米，整数，带千分位分隔）。
    static func groupedElevationMeters(_ meters: Double) -> String {
        let clamped = max(0, Int((meters.isFinite ? meters : 0).rounded()))
        return clamped.formatted(.number.grouping(.automatic))
    }

    /// 活动流相对时间文案（如 `今天 16:40` / `昨天 08:15` / `11月20日 17:30`）。
    static func relativeRideDate(
        _ date: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let dateComponents = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let hour = dateComponents.hour ?? 0
        let minute = dateComponents.minute ?? 0
        let timeText = String(format: "%02d:%02d", hour, minute)

        if calendar.isDate(date, inSameDayAs: now) {
            return "今天 \(timeText)"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天 \(timeText)"
        }

        let nowComponents = calendar.dateComponents([.year], from: now)
        let month = dateComponents.month ?? 1
        let day = dateComponents.day ?? 1

        if dateComponents.year == nowComponents.year {
            return "\(month)月\(day)日 \(timeText)"
        }
        let year = dateComponents.year ?? 2026
        return "\(year)年\(month)月\(day)日 \(timeText)"
    }
}

/// 运动精密指标数值排版组件：原生窄体粗黑等宽数字（`.fontWidth(.condensed)` + `.monospacedDigit()`）+ 次级灰单位，按 `.firstTextBaseline` 紧贴排布。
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

    init(
        value: String,
        unit: String? = nil,
        valueFontSize: CGFloat = 22,
        valueWeight: Font.Weight = .bold,
        unitFontSize: CGFloat = 13,
        unitWeight: Font.Weight = .medium,
        valueColor: Color = VeloPalette.primaryText,
        unitColor: Color = VeloPalette.secondaryText,
        unitSpacing: CGFloat = 1.5
    ) {
        self.segments = [Segment(value, unit: unit)]
        self.valueFontSize = valueFontSize
        self.valueWeight = valueWeight
        self.unitFontSize = unitFontSize
        self.unitWeight = unitWeight
        self.valueColor = valueColor
        self.unitColor = unitColor
        self.unitSpacing = unitSpacing
        self.segmentSpacing = 5
    }

    init(
        segments: [Segment],
        valueFontSize: CGFloat = 22,
        valueWeight: Font.Weight = .bold,
        unitFontSize: CGFloat = 13,
        unitWeight: Font.Weight = .medium,
        valueColor: Color = VeloPalette.primaryText,
        unitColor: Color = VeloPalette.secondaryText,
        unitSpacing: CGFloat = 1.5,
        segmentSpacing: CGFloat = 5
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
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: segmentSpacing) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                HStack(alignment: .firstTextBaseline, spacing: unitSpacing) {
                    Text(segment.value)
                        .font(.system(size: valueFontSize, weight: valueWeight, design: .default))
                        .fontWidth(.condensed)
                        .monospacedDigit()
                        .foregroundStyle(valueColor)

                    if let unit = segment.unit, !unit.isEmpty {
                        Text(unit)
                            .font(.system(size: unitFontSize, weight: unitWeight, design: .default))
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

/// VeloPro 专属卡片材质修饰器：
/// - 浅色模式：纯净 `#FFFFFF` + 0.5pt 柔和暖灰边（`Color.black.opacity(0.05)`）+ 极轻环境影（`y: 2, blur: 10, opacity: 0.04`）；
/// - 深色模式：精密石墨灰 `#16161A` + 0.5pt 顶部阳极氧化金属微高光渐变描边（12% -> 3%）。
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
        let shadowRadius: CGFloat = isFloatingOverMap ? 18 : 10
        let shadowY: CGFloat = isFloatingOverMap ? 6 : 2

        content
            .background {
                if colorScheme == .light || isFloatingOverMap {
                    shape
                        .fill(VeloPalette.detailCardBackground)
                        .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: shadowY)
                } else {
                    shape
                        .fill(VeloPalette.detailCardBackground)
                }
            }
            .overlay {
                shape.strokeBorder(
                    VeloPalette.cardBorderGradient(for: colorScheme),
                    lineWidth: 0.5
                )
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

/// VeloPro 统一圆角卡片容器（浅色石膏纸白画布上的纯净白卡 / 深色哑光碳黑画布上的阳极氧化石墨灰卡）。
struct RideDetailCard<Content: View>: View {
    let innerPadding: CGFloat
    let content: Content

    init(
        innerPadding: CGFloat = 16,
        @ViewBuilder content: () -> Content
    ) {
        self.innerPadding = innerPadding
        self.content = content()
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(innerPadding)
            .veloCardChrome(cornerRadius: 20)
    }
}

/// 统一区块外标题（`20pt` Bold，置于各自圆角卡片上方左对齐）。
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
                .font(.system(size: 20, weight: .bold))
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

    init(
        label: String,
        systemImage: String,
        duration: TimeInterval = 1.1,
        diameter: CGFloat = 72,
        fillColor: Color,
        iconColor: Color = .white,
        ringColor: Color = VeloPalette.cyclingOrange,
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
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(labelColor)
                .lineLimit(1)
        }
        .onDisappear {
            cancelHold()
            didTrigger = false
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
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

/// 工业防误触长按进度按钮（保留兼容供其他页面复用）。
struct LongPressHoldButton: View {
    let title: String
    let systemImage: String
    let duration: TimeInterval
    let baseBackground: Color
    let progressFill: Color
    let foreground: Color
    let borderColor: Color
    let action: () -> Void

    @State private var progress: Double = 0
    @State private var isPressing = false
    @State private var didTrigger = false
    @State private var holdTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                baseBackground

                progressFill
                    .frame(width: max(0, proxy.size.width * progress))

                HStack(spacing: 8) {
                    Image(systemName: systemImage)
                        .font(.system(size: 15, weight: .semibold))
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(progress > 0.45 ? Color.white : foreground)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let bounds = CGRect(origin: .zero, size: proxy.size).insetBy(dx: -24, dy: -24)
                        if bounds.contains(value.location) {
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
        }
        .frame(height: 54)
        .onDisappear {
            cancelHold()
            didTrigger = false
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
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

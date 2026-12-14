//
//  AmapMapInitializer.swift
//  VeloPro
//
//  高德官方 iOS 3D 地图 SDK（AMap3DMap-NO-IDFA + AMapFoundation-NO-IDFA）合规初始化与纯逻辑几何配置中心：
//  - 严格在任何 MAMapView 创建前执行隐私合规展示/同意声明、API Key 注入与 HTTPS 开关；
//  - 提供与平台解耦的屏锚计算、连续重复点去重、多彩渐变折线索引构建等纯逻辑（支持模拟器全量单测）。
//

import CoreGraphics
import CoreLocation
import Foundation

#if canImport(MAMapKit) && canImport(AMapFoundationKit)
@preconcurrency import AMapFoundationKit
@preconcurrency import MAMapKit
#endif

/// 高德多彩渐变折线（`MAMultiPolyline` + `MAMultiColoredPolylineRenderer`）纯逻辑构建结果。
nonisolated struct AmapGradientPolylineSpec: Sendable, Equatable {
    let coordinates: [CLLocationCoordinate2D]
    let drawStyleIndexes: [Int]
    let colors: [RouteRGBA]

    static func == (lhs: AmapGradientPolylineSpec, rhs: AmapGradientPolylineSpec) -> Bool {
        guard lhs.coordinates.count == rhs.coordinates.count,
              lhs.drawStyleIndexes == rhs.drawStyleIndexes,
              lhs.colors == rhs.colors else {
            return false
        }
        for idx in lhs.coordinates.indices {
            if lhs.coordinates[idx].latitude != rhs.coordinates[idx].latitude ||
                lhs.coordinates[idx].longitude != rhs.coordinates[idx].longitude {
                return false
            }
        }
        return true
    }
}

/// 高德 3D 地图全局配置与纯逻辑几何辅助（`nonisolated Sendable`，支持严格并发与单元测试）。
nonisolated enum AmapMapConfiguration: Sendable {
    static let apiKeyInfoPlistKey = "VeloProAmapAPIKey"

    /// 从 `Info.plist` 读取高德地图 API Key（自动过滤空串、未展开占位符与示例值；缺失时返回空串）。
    static var apiKey: String {
        resolvedAPIKey(from: Bundle.main.infoDictionary)
    }

    static func resolvedAPIKey(from infoDictionary: [String: Any]?) -> String {
        sanitizeInjectedSecret(infoDictionary?[apiKeyInfoPlistKey] as? String)
    }

    private static func sanitizeInjectedSecret(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains("$(") || trimmed.contains("${") || trimmed.contains("<") || trimmed.contains(">") {
            return ""
        }
        let lower = trimmed.lowercased()
        let placeholderFragments = [
            "your_", "your-", "placeholder", "replace_me", "replace-me", "changeme", "example"
        ]
        if placeholderFragments.contains(where: { lower.contains($0) }) {
            return ""
        }
        return trimmed
    }

    /// 主骑行地图街道级近景默认缩放级别（约 16.2，清晰展现路网、水系与街区轮廓）。
    static let defaultLive2DZoomLevel: CGFloat = 16.2
    /// 主骑行地图 3D 立体视角默认缩放级别（>= 16.0 可稳定生效 50° 俯仰角与立体楼块）。
    static let defaultLive3DZoomLevel: CGFloat = 16.6
    /// 主骑行地图 3D 俯仰角（度）。
    static let defaultLive3DCameraDegree: CGFloat = 50.0
    /// 骑行详情大地图 3D 俯仰角（度，高德 <16 级缩放时最大支持 45°，>=16 级支持至 60°）。
    static let defaultDetail3DCameraDegree: CGFloat = 45.0
    /// 跟随态允许保留用户手动微调的缩放级别范围，超出时恢复街道级默认缩放。
    static let followZoomRange: ClosedRange<CGFloat> = 12.0...18.5

    /// 解析跟随态目标缩放级别。
    static func resolvedFollowZoomLevel(
        existingZoomLevel: CGFloat?,
        is3DEnabled: Bool,
        useDefaultZoom: Bool
    ) -> CGFloat {
        let fallback = is3DEnabled ? defaultLive3DZoomLevel : defaultLive2DZoomLevel
        guard !useDefaultZoom,
              let existingZoomLevel,
              existingZoomLevel.isFinite,
              followZoomRange.contains(existingZoomLevel) else {
            return fallback
        }
        return is3DEnabled ? max(existingZoomLevel, 16.0) : existingZoomLevel
    }

    /// 计算主骑行地图归一化锚点 Y 值（`0.0` 顶部 ~ `1.0` 底部），让当前位置蓝点精准落在顶部状态栏渐隐与底部悬浮白卡正中央。
    static func screenAnchorY(
        viewportHeight: CGFloat,
        topInset: CGFloat = 64,
        bottomInset: CGFloat
    ) -> CGFloat {
        guard viewportHeight.isFinite, viewportHeight > 120 else {
            return 0.5
        }
        let safeTop = min(max(topInset.isFinite ? topInset : 0, 0), viewportHeight * 0.35)
        let safeBottom = min(max(bottomInset.isFinite ? bottomInset : 0, 0), viewportHeight * 0.65)
        let visibleTop = safeTop
        let visibleBottom = max(visibleTop + 80, viewportHeight - safeBottom)
        let centerY = (visibleTop + visibleBottom) * 0.5
        let normalized = centerY / viewportHeight
        return min(max(normalized, 0.22), 0.52)
    }

    /// 去除连续重复或非法坐标（高德 `MAPolyline` / `MAMultiPolyline` 明确要求连续重复点必须去重，否则绘制异常）。
    static func deduplicateConsecutiveCoordinates(
        _ coordinates: [CLLocationCoordinate2D]
    ) -> [CLLocationCoordinate2D] {
        var result: [CLLocationCoordinate2D] = []
        result.reserveCapacity(coordinates.count)

        for coord in coordinates {
            guard coord.latitude.isFinite,
                  coord.longitude.isFinite,
                  abs(coord.latitude) <= 90.0,
                  abs(coord.longitude) <= 180.0 else {
                continue
            }
            if let last = result.last,
               abs(last.latitude - coord.latitude) < 1e-8,
               abs(last.longitude - coord.longitude) < 1e-8 {
                continue
            }
            result.append(coord)
        }
        return result
    }

    /// 为高德 `MAMultiPolyline` + `MAMultiColoredPolylineRenderer(isGradient: true)` 构建去重坐标与分段颜色锚点。
    /// - 严格控制索引锚点数量（默认最多 80 个），兼顾高德引擎抽稀性能与速度/心率渐变细腻度。
    static func buildMultiPolylineGradientSpec(
        from gradient: ColoredRouteGradient,
        smoothedCoordinates: [CLLocationCoordinate2D],
        maxColorAnchors: Int = 80
    ) -> AmapGradientPolylineSpec? {
        let pairCount = min(gradient.samples.count, smoothedCoordinates.count)
        guard pairCount >= 2 else { return nil }

        var coords: [CLLocationCoordinate2D] = []
        var sampleColors: [RouteRGBA] = []
        coords.reserveCapacity(pairCount)
        sampleColors.reserveCapacity(pairCount)

        for index in 0..<pairCount {
            let coord = smoothedCoordinates[index]
            guard coord.latitude.isFinite,
                  coord.longitude.isFinite,
                  abs(coord.latitude) <= 90.0,
                  abs(coord.longitude) <= 180.0 else {
                continue
            }
            if let last = coords.last,
               abs(last.latitude - coord.latitude) < 1e-8,
               abs(last.longitude - coord.longitude) < 1e-8 {
                continue
            }
            coords.append(coord)
            sampleColors.append(gradient.samples[index].color)
        }

        let count = coords.count
        guard count >= 2 else { return nil }

        if count == 2 {
            return AmapGradientPolylineSpec(
                coordinates: coords,
                drawStyleIndexes: [1],
                colors: [sampleColors[0], sampleColors[1]]
            )
        }

        let targetAnchors = min(max(2, maxColorAnchors), count - 1)
        let lastIndex = count - 1

        var indexes: [Int] = []
        var colors: [RouteRGBA] = []
        indexes.reserveCapacity(targetAnchors + 1)
        colors.reserveCapacity(targetAnchors + 1)

        // 首段 [0, 1] 锚定起点颜色，避免起跑阶段色阶滞后
        indexes.append(1)
        colors.append(sampleColors[0])

        let remainingSteps = max(1, targetAnchors - 1)
        for step in 1...remainingSteps {
            let rawIndex = Int((Double(step) * Double(lastIndex - 1) / Double(remainingSteps)).rounded()) + 1
            let clamped = min(max(rawIndex, 1), lastIndex)
            if let prev = indexes.last, clamped <= prev {
                continue
            }
            indexes.append(clamped)
            colors.append(sampleColors[clamped])
        }

        if indexes.last != lastIndex {
            indexes.append(lastIndex)
            colors.append(sampleColors[lastIndex])
        }

        return AmapGradientPolylineSpec(
            coordinates: coords,
            drawStyleIndexes: indexes,
            colors: colors
        )
    }

    /// 将任意角度归一化到高德 `rotationDegree` 有效区间 `[0, 360)`。
    static func normalizedRotationDegree(_ rawDegrees: Double) -> CGFloat {
        guard rawDegrees.isFinite else { return 0 }
        let mod = rawDegrees.truncatingRemainder(dividingBy: 360.0)
        let positive = mod < 0 ? mod + 360.0 : mod
        return CGFloat(positive)
    }
}

/// 高德 SDK 一次性全局合规初始化器（必须在任意 `MAMapView` 实例创建之前调用）。
@MainActor
enum AmapMapInitializer {
    private(set) static var isInitialized: Bool = false
    private(set) static var hasRegisteredAPIKey: Bool = false

    static func initializeIfNeeded() {
        guard !isInitialized else { return }
        isInitialized = true

        let apiKey = AmapMapConfiguration.apiKey
        guard !apiKey.isEmpty else { return }

        #if canImport(MAMapKit) && canImport(AMapFoundationKit)
        // 高德隐私合规强校验（必须早于 MAMapView 初始化，否则底图白屏）
        MAMapView.updatePrivacyShow(.didShow, privacyInfo: .didContain)
        MAMapView.updatePrivacyAgree(.didAgree)

        if let services = AMapServices.shared() {
            services.apiKey = apiKey
            services.enableHTTPS = true
            hasRegisteredAPIKey = true
        }
        #endif
    }
}

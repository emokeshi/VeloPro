//
//  RideLocationResolver.swift
//  VeloPro
//
//  苹果原生逆地理编码轻量服务：
//  - 使用 iOS 26+/27 `MKReverseGeocodingRequest` 解析骑行起点原始 WGS-84 坐标
//  - 将地址结构清洗为极简中文地名（如 "滨湖区, 中国" 或 "无锡市 · 滨湖区"）
//  - 严格遵守 Swift 6.4 并发安全规范，离线或解析失败时静默返回 nil，绝不阻塞主界面
//

import CoreLocation
import Foundation
import MapKit

/// 骑行起点地名解析协议（便于依赖注入与离线单元测试）。
nonisolated protocol RideLocationResolving: Sendable {
    func resolveLocationName(latitude: Double, longitude: Double) async -> String?
}

/// 逆地理编码结构化地址要素（纯逻辑 `Sendable` 快照，解耦 `MKMapItem` 便于单元测试）。
nonisolated struct RideLocationComponents: Sendable, Equatable {
    let district: String?
    let city: String?
    let region: String?
    let cityWithContext: String?
    let shortAddress: String?
    let fullAddress: String?

    init(
        district: String? = nil,
        city: String? = nil,
        region: String? = nil,
        cityWithContext: String? = nil,
        shortAddress: String? = nil,
        fullAddress: String? = nil
    ) {
        self.district = district
        self.city = city
        self.region = region
        self.cityWithContext = cityWithContext
        self.shortAddress = shortAddress
        self.fullAddress = fullAddress
    }
}

/// 骑行起点逆地理编码服务（基于 `MKReverseGeocodingRequest`）。
nonisolated struct RideLocationResolver: RideLocationResolving {
    static let shared = RideLocationResolver()

    /// 非行政区划的常见社区/园区后缀过滤表，避免将小区名或工业园区误判为区县。
    private static let excludedDistrictSuffixes: [String] = [
        "小区", "社区", "园区", "风景区", "景区", "工业区", "开发区", "片区",
        "生活区", "住宅区", "商业区", "办公区", "厂区", "校区", "港区", "站区",
        "服务区", "休息区", "停车区", "东区", "西区", "南区", "北区", "中区",
    ]

    init() {}

    /// 校验原始 WGS-84 坐标有效性。
    static func isValidCoordinate(latitude: Double, longitude: Double) -> Bool {
        latitude.isFinite
            && longitude.isFinite
            && abs(latitude) <= 90.0
            && abs(longitude) <= 180.0
    }

    /// 归一化国家/地区名称（如将 "中国大陆" 统一为简洁的 "中国"）。
    static func normalizeRegionName(_ raw: String?) -> String? {
        guard let cleaned = trimmedNonEmpty(raw) else { return nil }
        switch cleaned {
        case "中国大陆", "中华人民共和国", "China mainland", "Mainland China":
            return "中国"
        default:
            return cleaned
        }
    }

    /// 从中文短地址或完整地址中提取行政区县名（如 `滨湖区`、`浦东新区`、`昆山市`、`桐庐县`）。
    static func extractDistrict(from address: String?, cityName: String?) -> String? {
        guard let text = trimmedNonEmpty(address) else { return nil }
        let cleanCity = trimmedNonEmpty(cityName)

        // 优先策略 1：定位城市名之后的紧邻子串，精确匹配区/县/旗/新区/县级市
        if let city = cleanCity {
            let candidates = citySearchTokens(for: city)
            for token in candidates {
                if let range = text.range(of: token) {
                    let tail = String(text[range.upperBound...])
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，· ")))
                    if let matched = matchLeadingAdministrativeUnit(in: tail, allowCountyLevelCity: true),
                       matched != city,
                       !isExcludedDistrictName(matched) {
                        return matched
                    }
                }
            }
        }

        // 优先策略 2：若地址包含 "省" 或 "自治区"，从其之后匹配标准区/县/旗/新区
        if let provinceEnd = text.range(of: "自治区")?.upperBound ?? text.range(of: "省")?.upperBound {
            let afterProvince = String(text[provinceEnd...])
            if let matched = matchDistrictAnywhere(in: afterProvince),
               matched != cleanCity,
               !isExcludedDistrictName(matched) {
                return matched
            }
        }

        // 兜底策略 3：直接在地址文本中查找标准区/县/旗/新区（不含 "市"，避免把地级市误当作区县）
        if let matched = matchDistrictAnywhere(in: text),
           matched != cleanCity,
           !isExcludedDistrictName(matched) {
            return matched
        }

        return nil
    }

    /// 将逆地理编码地址要素格式化为简洁中文展示地名。
    /// - 优先展示 `区县, 国家/地区`（对齐 Strava 详情页，如 `滨湖区, 中国`）；
    /// - 缺少国家/地区但同时具备城市与区县时展示 `城市 · 区县`（如 `无锡市 · 滨湖区`）；
    /// - 缺少区县时回退 `城市, 国家/地区` 或系统 `cityWithContext`。
    static func formatLocationName(from components: RideLocationComponents) -> String? {
        let city = trimmedNonEmpty(components.city)
        let region = normalizeRegionName(components.region)
        let context = trimmedNonEmpty(components.cityWithContext)

        var district = trimmedNonEmpty(components.district)
            ?? extractDistrict(from: components.shortAddress, cityName: city)
            ?? extractDistrict(from: components.fullAddress, cityName: city)

        if let currentDistrict = district,
           let currentCity = city,
           currentDistrict == currentCity {
            district = nil
        }

        if let district, let region {
            return "\(district), \(region)"
        }
        if let city, let district {
            return "\(city) · \(district)"
        }
        if let city, let region {
            return "\(city), \(region)"
        }
        if let context {
            return context
        }
        return district ?? city ?? region
    }

    /// 异步逆地理编码骑行起点原始 WGS-84 坐标，失败或离线时静默返回 `nil`。
    func resolveLocationName(latitude: Double, longitude: Double) async -> String? {
        guard Self.isValidCoordinate(latitude: latitude, longitude: longitude) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }

        guard let components = await fetchAddressComponents(
            latitude: latitude,
            longitude: longitude
        ) else {
            return nil
        }
        return Self.formatLocationName(from: components)
    }

    // MARK: - MapKit iOS 27 原生逆地理编码调用

    @MainActor
    private func fetchAddressComponents(
        latitude: Double,
        longitude: Double
    ) async -> RideLocationComponents? {
        let location = CLLocation(latitude: latitude, longitude: longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else {
            return nil
        }
        request.preferredLocale = Locale(identifier: "zh_CN")

        do {
            let mapItems = try await request.mapItems
            guard !Task.isCancelled, let item = mapItems.first else {
                return nil
            }
            let representations = item.addressRepresentations
            let address = item.address
            let singleLineFull = representations?.fullAddress(
                includingRegion: false,
                singleLine: true
            ) ?? address?.fullAddress

            return RideLocationComponents(
                district: nil,
                city: representations?.cityName,
                region: representations?.regionName,
                cityWithContext: representations?.cityWithContext(.automatic),
                shortAddress: address?.shortAddress,
                fullAddress: singleLineFull
            )
        } catch {
            return nil
        }
    }

    // MARK: - 字符串提取辅助

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func citySearchTokens(for city: String) -> [String] {
        if city.hasSuffix("市") {
            return [city]
        }
        return ["\(city)市", city]
    }

    private static func matchLeadingAdministrativeUnit(
        in text: String,
        allowCountyLevelCity: Bool
    ) -> String? {
        let suffixPattern = allowCountyLevelCity
            ? "(?:自治县|新区|林区|特区|区|县|旗|市)"
            : "(?:自治县|新区|林区|特区|区|县|旗)"
        let pattern = "^[\\u4E00-\\u9FFF]{1,5}?\(suffixPattern)"
        return firstRegexMatch(in: text, pattern: pattern)
    }

    private static func matchDistrictAnywhere(in text: String) -> String? {
        let pattern = "[\\u4E00-\\u9FFF]{1,5}?(?:自治县|新区|林区|特区|区|县|旗)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for match in matches {
            let candidate = nsText.substring(with: match.range)
            if !isExcludedDistrictName(candidate),
               !candidate.contains("省"),
               !candidate.contains("市") {
                return candidate
            }
        }
        return nil
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)) else {
            return nil
        }
        return nsText.substring(with: match.range)
    }

    private static func isExcludedDistrictName(_ name: String) -> Bool {
        excludedDistrictSuffixes.contains { suffix in
            name == suffix || name.hasSuffix(suffix)
        }
    }
}

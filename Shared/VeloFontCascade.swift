//
//  VeloFontCascade.swift
//  VeloPro
//
//  静态回顾页面（活动列表 / 骑行详情 / 结算页 / 分享海报）唯一字体级联引擎：
//  - 拉丁字母与数字优先命中开源 Figtree 静态字重（比例数字）；
//  - 中文字符通过 UIFontDescriptor cascadeList 严格衔接同等字重的 PingFang SC；
//  - 骑行实时仪表盘与灵动岛/锁屏实时活动使用 Apple 原生 SF Pro 光学等宽体系（不经由此级联）。
//

import CoreText
import Foundation
import SwiftUI
import UIKit

/// VeloPro 统一字重映射（严格对应 bundled `Figtree` 4 个静态字重与同字重 `PingFang SC`）。
nonisolated enum VeloFontWeight: String, CaseIterable, Sendable {
    case regular
    case medium
    case semibold
    case bold

    var figtreePostScriptName: String {
        switch self {
        case .regular: "Figtree-Regular"
        case .medium: "Figtree-Medium"
        case .semibold: "Figtree-SemiBold"
        case .bold: "Figtree-Bold"
        }
    }

    var pingFangPostScriptName: String {
        switch self {
        case .regular: "PingFangSC-Regular"
        case .medium: "PingFangSC-Medium"
        case .semibold: "PingFangSC-Semibold"
        case .bold: "PingFangSC-Semibold"
        }
    }

    var systemUIFontWeight: UIFont.Weight {
        switch self {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
    }

    var swiftUIFontWeight: Font.Weight {
        switch self {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        }
    }

    init(swiftUIWeight: Font.Weight) {
        switch swiftUIWeight {
        case .bold, .heavy, .black:
            self = .bold
        case .semibold:
            self = .semibold
        case .medium:
            self = .medium
        default:
            self = .regular
        }
    }
}

/// 跨目标字体级联构建器（`Figtree` + 同字重 `PingFang SC`）。
nonisolated enum VeloFontCascade: Sendable {
    private static let tnumFeatureSettings: [[UIFontDescriptor.FeatureKey: Int]] = [
        [
            .type: kNumberSpacingType,
            .selector: kMonospacedNumbersSelector,
        ],
    ]

    /// 核验 4 个静态 `Figtree` 字重是否已全部成功注册至当前运行进程。
    static var isFigtreeRegistered: Bool {
        VeloFontWeight.allCases.allSatisfy {
            UIFont(name: $0.figtreePostScriptName, size: 16) != nil
        }
    }

    /// 构造主字体为 `Figtree`、中文回退级联为同字重 `PingFang SC` 的 `UIFont`（缺失时安全回退系统字体）。
    static func uiFont(
        size: CGFloat,
        weight: VeloFontWeight = .regular,
        tabularNumbers: Bool = false
    ) -> UIFont {
        guard UIFont(name: weight.figtreePostScriptName, size: size) != nil else {
            if tabularNumbers {
                return .monospacedDigitSystemFont(ofSize: size, weight: weight.systemUIFontWeight)
            }
            return .systemFont(ofSize: size, weight: weight.systemUIFontWeight)
        }

        let pingFangFallback = UIFontDescriptor(
            name: weight.pingFangPostScriptName,
            size: size
        )
        var attributes: [UIFontDescriptor.AttributeName: Any] = [
            .name: weight.figtreePostScriptName,
            .cascadeList: [pingFangFallback],
        ]
        if tabularNumbers {
            attributes[.featureSettings] = tnumFeatureSettings
        }
        let descriptor = UIFontDescriptor(fontAttributes: attributes)
        return UIFont(descriptor: descriptor, size: size)
    }

    /// 构造供 SwiftUI 使用的 `Figtree` + 同字重 `PingFang SC` 级联字体。
    static func font(
        size: CGFloat,
        weight: VeloFontWeight = .regular,
        tabularNumbers: Bool = false
    ) -> Font {
        Font(uiFont(size: size, weight: weight, tabularNumbers: tabularNumbers))
    }
}

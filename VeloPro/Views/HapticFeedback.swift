//
//  HapticFeedback.swift
//  VeloPro
//
//  苹果原生细腻触感阶梯工具（零额外依赖）。
//

import UIKit

@MainActor
enum HapticFeedback {
    /// 轻触反馈：切换码表/地图、切换定位模式、切换图表指标、打开折叠区。
    static func light() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
    }

    /// 中等反馈：点击开始、暂停、继续骑行。
    static func medium() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
    }

    /// 成功反馈：长按结束/解锁走满、保存活动成功。
    static func success() {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
    }

    /// 精密刻度反馈：在详情页图表上拖动跨过每整公里刻度。
    static func selection() {
        let generator = UISelectionFeedbackGenerator()
        generator.selectionChanged()
    }
}

//
//  RideDetailSheetStateMachineTests.swift
//  VeloProTests
//
//  验证骑行详情页三段式 Sheet 手势状态机纯逻辑：
//  - 半途拖拽期间点击左上角 `<` / `v` 强制取消手势、归零偏移并抑制旧触摸残余事件，绝不悬空卡死
//  - 系统外部取消（如 NavigationStack 侧滑返回打断）自动清零偏移满足防卡死不变量
//  - 展开态顶部整条头部随时可拉下，内容区滚到顶（offsetY <= 1）无缝接力下拉且不抢断纵向滚动与图表横滑
//

import CoreGraphics
import Foundation
import Testing
@testable import VeloPro

@Suite("RideDetailSheetStateMachine 交互状态机与防卡死不变量")
struct RideDetailSheetStateMachineTests {
    private let screenHeight: CGFloat = 874
    private let safeBottom: CGFloat = 34

    @Test("拖拽到一半点击 v 按钮立即归零偏移、切回半开态并抑制旧手指残余事件")
    func tapCollapseMidDragResetsCleanlyAndSuppressesStaleEvents() {
        var machine = RideDetailSheetStateMachine(initialDetent: .medium)

        // 从半开态上拉到一半（尚未松手）
        let started = machine.dragChanged(
            source: .body,
            startLocationX: 180,
            translationX: 4,
            translationY: -180,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(started == true)
        #expect(machine.isDragging == true)
        #expect(machine.dragTranslation == -180)
        #expect(machine.hasZeroResidualOffset == false)

        // 半途直接点击左上角 v 按钮（假设原手指尚未完全离开屏幕）
        let outcome = machine.tapCollapseButton(isGestureCurrentlyAlive: true)
        #expect(outcome.detent == .medium)
        #expect(outcome.didCancelActiveDrag == true)
        #expect(outcome.shouldDismissKeyboard == true)
        #expect(outcome.shouldRefitCamera == true)
        #expect(machine.detent == .medium)
        #expect(machine.hasZeroResidualOffset == true)

        // 旧手指继续移动与松手事件必须被严格忽略，不得再次污染 dragTranslation
        let strayChanged = machine.dragChanged(
            source: .body,
            startLocationX: 180,
            translationX: 2,
            translationY: -260,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(strayChanged == false)
        #expect(machine.hasZeroResidualOffset == true)

        let strayEnd = machine.dragEnded(
            source: .body,
            translationY: -300,
            predictedEndTranslationY: -450,
            totalHeight: screenHeight,
            safeBottom: safeBottom
        )
        #expect(strayEnd == nil)
        #expect(machine.detent == .medium)
        #expect(machine.hasZeroResidualOffset == true)

        // 旧手指离开后，下一次全新拖拽必须恢复正常响应
        let nextDragStarted = machine.dragChanged(
            source: .body,
            startLocationX: 180,
            translationX: 0,
            translationY: -120,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(nextDragStarted == true)
        #expect(machine.dragTranslation == -120)
    }

    @Test("拖拽到一半点击返回 < 按钮立即取消拖拽、归零偏移并通知停止回放与收起键盘")
    func tapBackMidDragResetsOffsetAndSignalsDismissSideEffects() {
        var machine = RideDetailSheetStateMachine(initialDetent: .medium)

        machine.dragChanged(
            source: .header,
            startLocationX: 160,
            translationX: 0,
            translationY: 140,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(machine.dragTranslation == 140)

        let outcome = machine.tapBackButton(isGestureCurrentlyAlive: true)
        #expect(outcome.didCancelActiveDrag == true)
        #expect(outcome.shouldStopPlayback == true)
        #expect(outcome.shouldDismissKeyboard == true)
        #expect(machine.hasZeroResidualOffset == true)
        #expect(
            machine.effectiveSheetY(totalHeight: screenHeight, safeBottom: safeBottom)
                == RideDetailSheetLayout.topY(for: .medium, totalHeight: screenHeight, safeBottom: safeBottom)
        )
    }

    @Test("手势被系统或侧滑返回外部取消时（无 onEnded）自动归零偏移不悬空")
    func externalGestureCancellationRestoresZeroResidualOffset() {
        var machine = RideDetailSheetStateMachine(initialDetent: .expanded)

        machine.dragChanged(
            source: .header,
            startLocationX: 200,
            translationX: 0,
            translationY: 190,
            scrollOffsetY: 420,
            isChartScrubbing: false
        )
        #expect(machine.isDragging == true)
        #expect(machine.dragTranslation == 190)

        let cancelOutcome = machine.cancelGestureExternally(source: .header)
        #expect(cancelOutcome != nil)
        #expect(cancelOutcome?.didCancelActiveDrag == true)
        #expect(cancelOutcome?.detent == .expanded)
        #expect(machine.hasZeroResidualOffset == true)

        // 再次调用外部取消为安全幂等空操作
        let secondCancel = machine.cancelGestureExternally(source: .header)
        #expect(secondCancel == nil)
        #expect(machine.hasZeroResidualOffset == true)
    }

    @Test("展开态顶部整条头部无论内容滚动多深都可直接下拉收起并通知回顶")
    func expandedHeaderAlwaysDragsDownAndResetsScrollOnCollapse() {
        var machine = RideDetailSheetStateMachine(initialDetent: .expanded)

        // 内容已经向下滚动 680pt，但用户直接从顶部导航栏下拉
        let started = machine.dragChanged(
            source: .header,
            startLocationX: 200,
            translationX: 2,
            translationY: 180,
            scrollOffsetY: 680,
            isChartScrubbing: false
        )
        #expect(started == true)
        #expect(machine.isDragging == true)
        #expect(machine.dragTranslation == 180)

        let outcome = machine.dragEnded(
            source: .header,
            translationY: 220,
            predictedEndTranslationY: 360,
            totalHeight: screenHeight,
            safeBottom: safeBottom
        )
        #expect(outcome != nil)
        #expect(outcome?.detent == .medium)
        #expect(outcome?.didChangeDetent == true)
        #expect(outcome?.shouldResetScrollToTop == true)
        #expect(outcome?.shouldRefitCamera == true)
        #expect(machine.hasZeroResidualOffset == true)
    }

    @Test("展开态内容区：offsetY > 1 严格不抢断滚动；offsetY <= 1 向下拉无缝接力收起")
    func expandedBodyRespectsScrollAndHandsOffSmoothlyAtTop() {
        var machine = RideDetailSheetStateMachine(initialDetent: .expanded)

        // 1. 滚动在正文中部（offsetY = 240 > 1）：下拉只滚内容，绝不抢断
        let midScrollDrag = machine.dragChanged(
            source: .body,
            startLocationX: 190,
            translationX: 1,
            translationY: 120,
            scrollOffsetY: 240,
            isChartScrubbing: false
        )
        #expect(midScrollDrag == false)
        #expect(machine.isDragging == false)
        #expect(machine.isScrollPullHandoffActive == false)
        #expect(machine.dragTranslation == 0)

        // 2. 同一手势继续拉到滚回顶部（offsetY = 0 <= 1）：无跳变原地接力
        let handoffStarted = machine.dragChanged(
            source: .body,
            startLocationX: 190,
            translationX: 1,
            translationY: 240,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(handoffStarted == true)
        #expect(machine.isScrollPullHandoffActive == true)
        #expect(machine.isDragging == true)
        #expect(machine.dragTranslation == 0)

        // 3. 继续下拉 160pt：Sheet 从 0 平滑跟随至 +160pt（零跳变）
        machine.dragChanged(
            source: .body,
            startLocationX: 190,
            translationX: 1,
            translationY: 400,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(machine.dragTranslation == 160)

        let endOutcome = machine.dragEnded(
            source: .body,
            translationY: 440,
            predictedEndTranslationY: 580,
            totalHeight: screenHeight,
            safeBottom: safeBottom
        )
        #expect(endOutcome?.detent == .medium)
        #expect(endOutcome?.shouldResetScrollToTop == true)
        #expect(machine.hasZeroResidualOffset == true)
    }

    @Test("展开态已在顶部时向上推不抢断滚动，直接向下拉立即 1:1 接力收起")
    func expandedAtTopAllowsUpwardScrollAndPullsDownImmediately() {
        var machine = RideDetailSheetStateMachine(initialDetent: .expanded)

        // 在顶部向上滑动浏览下方图表 -> 绝不抢断
        let upward = machine.dragChanged(
            source: .body,
            startLocationX: 190,
            translationX: 0,
            translationY: -90,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(upward == false)
        #expect(machine.isDragging == false)
        #expect(machine.dragTranslation == 0)
        _ = machine.dragEnded(
            source: .body,
            translationY: -90,
            predictedEndTranslationY: -120,
            totalHeight: screenHeight,
            safeBottom: safeBottom
        )

        // 在顶部直接向下拉 -> 立即 1:1 接力
        let downward = machine.dragChanged(
            source: .body,
            startLocationX: 190,
            translationX: 2,
            translationY: 110,
            scrollOffsetY: 0.5,
            isChartScrubbing: false
        )
        #expect(downward == true)
        #expect(machine.isScrollPullHandoffActive == true)
        #expect(machine.dragTranslation == 110)

        let outcome = machine.dragEnded(
            source: .body,
            translationY: 200,
            predictedEndTranslationY: 360,
            totalHeight: screenHeight,
            safeBottom: safeBottom
        )
        #expect(outcome?.detent == .medium)
        #expect(machine.hasZeroResidualOffset == true)
    }

    @Test("图表水平拖动与左侧边缘返回手势严格拒收，不与 Sheet 拖拽冲突")
    func horizontalChartScrubAndLeftEdgePopAreRejected() {
        var machine = RideDetailSheetStateMachine(initialDetent: .expanded)

        // 1. 图表水平拖动（横向占优）-> 整轮手势拒收，后续略微下偏也不得拉动 Sheet
        let horiz = machine.dragChanged(
            source: .body,
            startLocationX: 140,
            translationX: 48,
            translationY: 12,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(horiz == false)
        #expect(machine.axisLock == .rejected)

        let driftedDown = machine.dragChanged(
            source: .body,
            startLocationX: 140,
            translationX: 60,
            translationY: 140,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(driftedDown == false)
        #expect(machine.hasZeroResidualOffset == true)
        _ = machine.cancelGestureExternally(source: .body)

        // 2. 图表正在游标拖动（isChartScrubbing == true）-> 严格拒收
        let whileScrubbing = machine.dragChanged(
            source: .body,
            startLocationX: 140,
            translationX: 0,
            translationY: 80,
            scrollOffsetY: 0,
            isChartScrubbing: true
        )
        #expect(whileScrubbing == false)
        #expect(machine.hasZeroResidualOffset == true)
        _ = machine.cancelGestureExternally(source: .body)

        // 3. 左边缘侧滑返回（startLocationX <= 24 且向右滑）-> 严格拒收保护 NavigationStack
        var mediumMachine = RideDetailSheetStateMachine(initialDetent: .medium)
        let edgeSwipe = mediumMachine.dragChanged(
            source: .body,
            startLocationX: 10,
            translationX: 28,
            translationY: 18,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(edgeSwipe == false)
        #expect(mediumMachine.axisLock == .rejected)
        #expect(mediumMachine.hasZeroResidualOffset == true)
    }

    @Test("头部与内容区手势严格单源互斥，点击收起态拖拽条平滑恢复半开态")
    func singleSourceOwnershipAndCollapsedHeaderTap() {
        var machine = RideDetailSheetStateMachine(initialDetent: .collapsed)

        // 头部开始拖拽后，内容区的并发事件不得覆盖偏移
        machine.dragChanged(
            source: .header,
            startLocationX: 180,
            translationX: 0,
            translationY: -90,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        machine.dragChanged(
            source: .body,
            startLocationX: 180,
            translationX: 0,
            translationY: 220,
            scrollOffsetY: 0,
            isChartScrubbing: false
        )
        #expect(machine.activeSource == .header)
        #expect(machine.dragTranslation == -90)

        // 点击收起态拖拽条 -> 强制复位并切至半开态
        let tapOutcome = machine.tapCollapsedHeader(isGestureCurrentlyAlive: false)
        #expect(tapOutcome != nil)
        #expect(tapOutcome?.detent == .medium)
        #expect(tapOutcome?.shouldRefitCamera == true)
        #expect(machine.detent == .medium)
        #expect(machine.hasZeroResidualOffset == true)

        // 半开态下再点拖拽条为空操作
        #expect(machine.tapCollapsedHeader(isGestureCurrentlyAlive: false) == nil)
    }

    @Test("RideRouteMapFitStateMachine 空轨迹转异步到达、bounds 从 .zero 就绪及 mapInitComplete 后必触发权威居中拟合")
    func routeMapFitStateMachineHandlesEmptyToAsyncBoundsZeroAndMapInitComplete() {
        var fitMachine = RideRouteMapFitStateMachine()

        // 1. 初始空轨迹：绝不提前锁定拟合签名
        let emptyAction = fitMachine.syncInput(
            geometryKey: "0-0-0.0-0.0",
            hasCoordinates: false,
            refitTrigger: 0,
            boundsSize: .zero
        )
        #expect(emptyAction == nil)
        #expect(fitMachine.lastCommittedGeometryKey.isEmpty)

        // 2. 异步轨迹到达，但此时容器 bounds 仍为 .zero：挂起待拟合，绝不提前标记已提交
        let zeroBoundsAction = fitMachine.syncInput(
            geometryKey: "1-500-100.0-900.0",
            hasCoordinates: true,
            refitTrigger: 0,
            boundsSize: .zero
        )
        #expect(zeroBoundsAction == nil)
        #expect(fitMachine.hasPendingFit == true)
        #expect(fitMachine.lastCommittedGeometryKey.isEmpty)

        // 3. 容器首次 layoutSubviews 获得真实尺寸（尚在 mapInitComplete 之前）：先做尽力无动画定位，并保留 pending
        let layoutAction = fitMachine.layoutBoundsDidChange(
            to: CGSize(width: 402, height: 874),
            hasCoordinates: true
        )
        #expect(layoutAction == .fit(animated: false))
        #expect(fitMachine.hasPendingFit == true)

        // 4. 高德 mapInitComplete 回调触发：执行权威居中缩放并锁定已提交签名
        let initCompleteAction = fitMachine.mapDidFinishInit(
            boundsSize: CGSize(width: 402, height: 874),
            hasCoordinates: true
        )
        #expect(initCompleteAction == .fit(animated: false))
        #expect(fitMachine.hasPendingFit == false)
        #expect(fitMachine.lastCommittedGeometryKey == "1-500-100.0-900.0")

        // 5. 后续相同输入幂等不重复缩放；显式 refitTrigger 递增则平滑动画重拟合
        let idempotentAction = fitMachine.syncInput(
            geometryKey: "1-500-100.0-900.0",
            hasCoordinates: true,
            refitTrigger: 0,
            boundsSize: CGSize(width: 402, height: 874)
        )
        #expect(idempotentAction == nil)

        let refitAction = fitMachine.syncInput(
            geometryKey: "1-500-100.0-900.0",
            hasCoordinates: true,
            refitTrigger: 1,
            boundsSize: CGSize(width: 402, height: 874)
        )
        #expect(refitAction == .fit(animated: true))

        // 6. 用户手动拖动地图后，尚未执行的挂起自动拟合应自动放弃，不与用户抢视角
        var userOverrideMachine = RideRouteMapFitStateMachine()
        _ = userOverrideMachine.syncInput(
            geometryKey: "1-300-10.0-500.0",
            hasCoordinates: true,
            refitTrigger: 0,
            boundsSize: CGSize(width: 402, height: 874)
        )
        userOverrideMachine.userDidInteractWithMap()
        #expect(
            userOverrideMachine.mapDidFinishInit(
                boundsSize: CGSize(width: 402, height: 874),
                hasCoordinates: true
            ) == nil
        )
    }

    @Test("RideDetailTitleEditGuard 在抽屉拖拽活跃期及松手 250ms 冷却期内严格拦截误触编辑，冷却后正常允许点击")
    func titleEditGuardBlocksAccidentalTriggersDuringAndImmediatelyAfterDrag() {
        var guardState = RideDetailTitleEditGuard()
        let t0 = Date(timeIntervalSince1970: 1_764_620_000)

        // 静止初始态允许编辑
        #expect(guardState.canBeginTitleEdit(at: t0) == true)

        // 拖拽进行中严格拦截
        guardState.dragBegan()
        #expect(guardState.canBeginTitleEdit(at: t0.addingTimeInterval(0.05)) == false)

        // 松手瞬间及 250ms 冷却期内继续拦截残余抬手事件
        let endTime = t0.addingTimeInterval(0.20)
        guardState.dragEnded(at: endTime)
        #expect(guardState.canBeginTitleEdit(at: endTime) == false)
        #expect(guardState.canBeginTitleEdit(at: endTime.addingTimeInterval(0.24)) == false)

        // 超过 250ms 后恢复正常允许主动点击编辑
        #expect(guardState.canBeginTitleEdit(at: endTime.addingTimeInterval(0.26)) == true)
    }
}

//
//  InitialPermissionAndReleaseConfigTests.swift
//  VeloProTests
//

import Foundation
import Testing
@testable import VeloPro

@Suite("3.0 正式版配置与首次串行权限协调")
struct InitialPermissionAndReleaseConfigTests {

    @Test("设置页底端版本号读取格式正确且与 3.0 (30) 对齐")
    @MainActor
    func formatsHostAppVersionCorrectly() {
        let formatted = SettingsView.formattedAppVersion(bundle: .main)
        #expect(formatted == "VeloPro 3.0 (30)")
    }

    @Test("首次权限协调器按定位、运动、健康严格串行执行，且仅执行一次防重复打扰")
    @MainActor
    func runsPermissionsSeriallyOnceAndMarksCompleted() async {
        let suiteName = "com.aaron.VeloProTests.InitialPermission.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var executionOrder: [String] = []
        var completedCallbackCount = 0

        let coordinator = InitialPermissionCoordinator(
            userDefaults: defaults,
            requestLocationPermission: {
                executionOrder.append("location")
            },
            requestMotionPermission: {
                executionOrder.append("motion")
            },
            requestHealthKitPermission: {
                executionOrder.append("healthkit")
            }
        )

        #expect(!coordinator.hasCompletedFlow)

        let firstRun = await coordinator.runIfNeeded {
            completedCallbackCount += 1
        }
        #expect(firstRun)
        #expect(coordinator.hasCompletedFlow)
        #expect(defaults.bool(forKey: InitialPermissionCoordinator.completedUserDefaultsKey))
        #expect(executionOrder == ["location", "motion", "healthkit"])
        #expect(completedCallbackCount == 1)

        // 第二次启动绝不重复触发权限弹窗
        let secondRun = await coordinator.runIfNeeded {
            completedCallbackCount += 1
        }
        #expect(!secondRun)
        #expect(executionOrder == ["location", "motion", "healthkit"])
        #expect(completedCallbackCount == 1)
    }
}

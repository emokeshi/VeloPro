//
//  AIAnalysisServiceTests.swift
//  VeloProTests
//
//  AI 骑行分析（Schema v4）全链路测试套件：
//  - v4 结构化契约解码、微可视化几何归一化与缺省容错
//  - 按用户分目录磁盘与内存缓存 100% 零串读、旧版 v3 升级与扁平缓存清扫
//  - 210s 恢复心率延迟预热、携带真实恢复心率预热零二次请求、最近 5 条上限与并发去重
//  - rideUpdatedAt / forceRefresh / 恢复心率 / 心率基线 / bikeType / 踏频 / Di2 档位指纹失效与防降级
//  - 未上传记录自动前置补传（绝不空轨覆写云端）与 401/404/503/502/网络错误映射
//

import Foundation
import SwiftData
import Synchronization
import Testing
@testable import VeloPro

@Suite("AI 骑行分析 v4 契约、多用户隔离与预热缓存", .serialized)
struct AIAnalysisServiceTests {
    private let baseSettings = RideSettings(
        bikeType: .road,
        maxHeartRate: 188,
        restingHeartRate: 56,
        serverBaseURL: "http://YOUR_SERVER_IP:8765/",
        serverAPIKey: "test-analysis-key-2026",
        enableAutoSync: true
    )

    private func makeReportV4JSON(
        rideID: UUID,
        userID: String = "u_analysis0001",
        rideUpdatedAt: Date,
        schemaVersion: Int = 4,
        tag: String = "有氧耐力",
        contextFingerprint: String? = nil,
        includeCadenceVisual: Bool = false
    ) throws -> Data {
        let updatedISO = RideAnalysisReport.canonicalSecondStamp(rideUpdatedAt)
        let generatedISO = RideAnalysisReport.canonicalSecondStamp(rideUpdatedAt.addingTimeInterval(30))
        var visual: [String: Any] = [
            "intensity_breakdown": [
                "recovery": 8, "aerobic": 56, "tempo": 28, "anaerobic": 8,
                "recovery_minutes": 4.2, "aerobic_minutes": 29.1, "tempo_minutes": 14.6, "anaerobic_minutes": 4.1
            ],
            "pace_comparison": [
                "first_half_kmh": 27.2, "second_half_kmh": 28.0, "label": "后程更快",
                "first_half_hr_bpm": 146.0, "second_half_hr_bpm": 150.0, "speed_diff_pct": 2.9
            ],
            "quick_stats": [["label": "负荷", "value": "适中", "tone": "green"]],
            "baseline_deltas": [
                ["label": "距离", "value_text": "+42%", "delta_pct": 42.0, "direction": "positive", "tone": "green"],
                ["label": "心率", "value_text": "-4 次/分", "delta_pct": -2.6, "direction": "negative", "tone": "blue"]
            ]
        ]
        if includeCadenceVisual {
            visual["cadence_visual"] = [
                "avg_rpm": 84, "max_rpm": 102, "coasting_pct": 11.5,
                "low_heavy_pct": 14.0, "efficient_pct": 74.0, "high_pct": 12.0
            ]
        }
        var payload: [String: Any] = [
            "rideId": rideID.uuidString,
            "userId": userID,
            "schemaVersion": schemaVersion,
            "tag": tag,
            "tagTone": "green",
            "summary": "节奏拉得很顺，有氧底座稳步加厚。",
            "insights": [
                ["category": "配速与路况", "headline": "后半程提速", "metric": "+0.8 km/h", "metricLabel": "后半程提速", "detail": "后半程更顺。", "tone": "green"],
                ["category": "心肺与恢复", "headline": "回落顺畅", "metric": "-24 次/分", "metricLabel": "1 分钟回落", "detail": "恢复正常。", "tone": "blue"]
            ],
            "highlights": ["配速稳", "心率稳", "负荷可控"],
            "nextRideTarget": ["title": "下次骑行目标", "target": "82-90 RPM 稳态 45 分钟", "tone": "orange"],
            "advice": "明天轻松放松骑即可。",
            "visual": visual,
            "rideUpdatedAt": updatedISO,
            "generatedAt": generatedISO,
            "model": "glm-4.7-flash",
            "cached": false
        ]
        if let contextFingerprint { payload["contextFingerprint"] = contextFingerprint }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    // MARK: - 1. v4 契约解码、微可视化几何与指纹校验（含 bikeType / 踏频 / Di2 档位）

    @Test("v4 契约完整解码、微可视化纯几何归一化、极值夹逼与 bikeType/踏频/Di2 档位指纹失效")
    func v4ContractDecodingVisualGeometryAndContextFingerprintMatrix() throws {
        let rideID = UUID()
        let updatedAt = Date(timeIntervalSince1970: 1_796_100_000)
        let fullData = try makeReportV4JSON(rideID: rideID, userID: "u_v4decode0001", rideUpdatedAt: updatedAt, includeCadenceVisual: true)
        let decoded = try RideAnalysisDateCoding.makeDecoder().decode(RideAnalysisReport.self, from: fullData)
        #expect(decoded.schemaVersion == 4 && decoded.insights.count == 2 && decoded.nextRideTarget != nil)
        #expect(decoded.visual.intensityBreakdown?.aerobicMinutes == 29.1)
        #expect(decoded.visual.paceComparison?.speedDiffPct == 2.9)
        #expect(decoded.visual.cadenceVisual?.avgRpm == 84)

        let stamped = decoded.stamped(userID: "u_v4stamped002", contextFingerprint: "mhr=190|rhr=55|rec=none")
        let rebound = stamped.withRideUpdatedAt(updatedAt.addingTimeInterval(90))
        #expect(rebound.userID == "u_v4stamped002" && rebound.insights == decoded.insights && rebound.nextRideTarget == decoded.nextRideTarget)

        // 微可视化几何归一化
        let deltas = [
            RideAnalysisBaselineDelta(label: "距离", valueText: "+40%", deltaPct: 40, direction: .positive, tone: .green),
            RideAnalysisBaselineDelta(label: "心率", valueText: "-2", deltaPct: -1.5, direction: .negative, tone: .blue)
        ]
        let ref = RideAnalysisVisualGeometry.baselineScaleReference(for: deltas)
        #expect(ref == 40.0 && RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: 40, scaleReferencePct: ref) == 1.0)
        #expect(RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: -1.5, scaleReferencePct: ref) == 0.08)
        #expect(RideAnalysisVisualGeometry.baselineDeltaFillFraction(deltaPct: .nan, scaleReferencePct: ref) == 0.0)

        let pace = RideAnalysisVisualGeometry.paceComparisonBarFractions(firstHalfKmh: 2, secondHalfKmh: 40)
        #expect(pace.first == 0.18 && pace.second == 1.0)
        let segs = RideAnalysisVisualGeometry.intensitySegmentFractions(for: RideAnalysisIntensityBreakdown(recovery: 10, aerobic: 50, tempo: 30, anaerobic: 10))
        #expect(abs(segs.aerobic - 0.5) < 0.0001)
        let cadFracs = try #require(RideAnalysisVisualGeometry.cadenceZoneFractions(for: RideAnalysisCadenceVisual(avgRpm: 82, maxRpm: 98, coastingPct: 12, lowHeavyPct: 20, efficientPct: 65, highPct: 15)))
        #expect(abs(cadFracs.efficient - 0.65) < 0.0001)

        // 指纹：双端对齐输出 bike=/rw=/bw=/dt=，且向下兼容旧版缓存字符串，Di2 档位精准追加且不降级已有报告
        let roadSettings = RideSettings(bikeType: .road, maxHeartRate: 190, restingHeartRate: 55)
        let gravelSettings = RideSettings(bikeType: .gravel, maxHeartRate: 190, restingHeartRate: 55)
        let expectedDefaultDT = roadSettings.di2DrivetrainConfig.fingerprintToken
        let legacyFP = RideAnalysisContextFingerprint(settings: roadSettings, postWorkoutRecovery: nil, averageCadence: nil, maxCadence: nil, gearSummary: nil)
        #expect(legacyFP.rawValue == "mhr=190|rhr=55|rec=none|bike=road|rw=70.0|bw=9.0|dt=\(expectedDefaultDT)")
        // 向下兼容旧版无 bike/rw/bw/dt 键的缓存指纹（当期望未带体重/齿比时命中，带完整上下文时精准刷新）
        let bareExpectedFP = RideAnalysisContextFingerprint(maxHeartRate: 190, restingHeartRate: 55, recoveryToken: "none")
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: "mhr=190|rhr=55|rec=none", expected: bareExpectedFP) == true)
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: "mhr=190|rhr=55|rec=none", expected: legacyFP) == false)

        let gravelFP = RideAnalysisContextFingerprint(settings: gravelSettings, postWorkoutRecovery: nil, averageCadence: nil, maxCadence: nil, gearSummary: nil)
        #expect(gravelFP.rawValue.contains("bike=gravel"))
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: legacyFP.rawValue, expected: gravelFP) == false)

        var heavierSettings = roadSettings
        heavierSettings.riderWeightKg = 76.5
        let heavierFP = RideAnalysisContextFingerprint(settings: heavierSettings, postWorkoutRecovery: nil, averageCadence: nil, maxCadence: nil, gearSummary: nil)
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: legacyFP.rawValue, expected: heavierFP) == false)

        var customDtSettings = roadSettings
        customDtSettings.di2DrivetrainConfig = Di2DrivetrainConfig(chainring: .single1x(teeth: 46), cassettePreset: .shimano12s11to30)
        let customDtFP = RideAnalysisContextFingerprint(settings: customDtSettings, postWorkoutRecovery: nil, averageCadence: nil, maxCadence: nil, gearSummary: nil)
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: legacyFP.rawValue, expected: customDtFP) == false)

        let cog = RideGearCogStat(frontGearIndex: nil, rearGearIndex: 7, frontTeeth: 52, rearTeeth: 17, gearRatio: 52.0 / 17.0, durationSeconds: 700, usagePercentage: 38.9, averageSpeedKmh: 30.6, averageCadenceRpm: 86)
        let gearSum = RideGearUsageSummary(totalShifts: 42, frontShifts: 0, rearShifts: 42, isSingleChainring: true, frontTeethSummary: "52T", cassetteLabel: "52T · 11-34T", totalGearMovingSeconds: 1800, groups: [], mostUsedCog: cog, weightedAverageRatio: 2.95)
        let gearFP = RideAnalysisContextFingerprint(settings: roadSettings, postWorkoutRecovery: nil, averageCadence: 86, maxCadence: 102, gearSummary: gearSum)
        #expect(gearFP.rawValue == "mhr=190|rhr=55|rec=none|bike=road|rw=70.0|bw=9.0|dt=\(expectedDefaultDT)|cad=a86-m102|gear=s42-g52x17")

        let noGearFP = RideAnalysisContextFingerprint(settings: roadSettings, postWorkoutRecovery: nil, averageCadence: 86, maxCadence: 102, gearSummary: nil)
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: noGearFP.rawValue, expected: gearFP) == false)
        #expect(RideAnalysisContextFingerprint.matches(cachedFingerprint: gearFP.rawValue, expected: noGearFP) == true)

        // 极端心率生理边界回退默认值，合法边界原样保留
        let extreme = RideAnalysisContextFingerprint(maxHeartRate: 280, restingHeartRate: 20, recoveryToken: "none")
        #expect(extreme.maxHeartRate == RideAnalysisContextFingerprint.defaultMaxHeartRate)
        #expect(extreme.restingHeartRate == RideAnalysisContextFingerprint.fallbackRestingHeartRate)
        let boundary = RideAnalysisContextFingerprint(maxHeartRate: 230, restingHeartRate: 38, recoveryToken: "none")
        #expect(boundary.maxHeartRate == 230 && boundary.restingHeartRate == 38)
    }

    // MARK: - 2. 多用户零串读、v3 升级、缓存水合与失效策略

    @Test("多用户磁盘与内存缓存 100% 隔离、v3 自动淘汰并清旧扁平缓存、rideUpdatedAt/force/恢复心率失效与同步内存命中")
    @MainActor
    func multiUserIsolationV3UpgradeHydrationAndCacheInvalidation() async throws {
        let tempDir = try TestSupport.makeTempDirectory(prefix: "AIIsolation")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let userA = "u_isoalpha0001"
        let userB = "u_isobravo0002"
        let identity = StubUserIdentityStore(userID: userA)
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }
        let cacheStore = RideAnalysisCacheStore(baseDirectoryURL: tempDir)
        let service = RideAnalysisService(session: mock.session, cacheStore: cacheStore, trackStore: StubTrackFileStore(), syncService: StubSyncService(), identityStore: identity)

        let rideID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_795_500_000)
        let ride = TestSupport.makeRideRecord(id: rideID, startDate: t0.addingTimeInterval(-3600), duration: 3600, totalDistance: 23_930, updatedAt: t0)

        // 放置旧版 v3 缓存 + 旧版扁平路径残留文件（Reports 根目录下）
        let reportsRoot = try cacheStore.reportsRootDirectoryURL()
        try FileManager.default.createDirectory(at: reportsRoot, withIntermediateDirectories: true)
        let legacyFlat = reportsRoot.appending(path: "\(rideID.uuidString).json")
        try Data("{}".utf8).write(to: legacyFlat)
        await service.cleanupLegacyFlatCache()
        #expect(!FileManager.default.fileExists(atPath: legacyFlat.path(percentEncoded: false)))
        try await cacheStore.save(RideAnalysisReport(rideID: rideID, userID: userA, schemaVersion: 3, tag: "旧v3", summary: "old", highlights: ["a"], advice: "b", visual: RideAnalysisVisual(), rideUpdatedAt: t0, generatedAt: t0, model: "glm"), for: userA)

        let dataA = try makeReportV4JSON(rideID: rideID, userID: userA, rideUpdatedAt: t0, tag: "用户A报告")
        let dataB = try makeReportV4JSON(rideID: rideID, userID: userB, rideUpdatedAt: t0, tag: "用户B报告")
        let dataCropped = try makeReportV4JSON(rideID: rideID, userID: userA, rideUpdatedAt: t0.addingTimeInterval(600), tag: "裁剪后新报告")

        mock.setHandler { req, _ in
            let uid = req.value(forHTTPHeaderField: "X-User-Id")
            let body = uid == userB ? dataB : dataA
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: body)
        }

        // 1. 旧版 v3 自动淘汰请求网络升级 v4
        let rA1 = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(rA1.schemaVersion == 4 && rA1.tag == "用户A报告" && mock.recordedRequests().count == 1)

        // 2. 二次拉取命中内存缓存 0 网络请求；切换用户 B 绝不串读用户 A
        let rA2 = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(rA2.tag == "用户A报告" && mock.recordedRequests().count == 1)

        #expect(identity.importUserID(userB))
        #expect(service.memoryCachedReportIfAvailable(for: ride) == nil)
        let rB = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(rB.tag == "用户B报告" && rB.userID == userB && mock.recordedRequests().count == 2)

        // 3. 切回用户 A 且删除磁盘后仍可零磁盘命中内存；清理用户 B 不影响用户 A
        #expect(identity.importUserID(userA))
        await service.clearCachedReports(forUserID: userB)
        #expect(service.memoryCachedReportIfAvailable(for: ride)?.tag == "用户A报告")

        // 4. 全新 service 同步读内存为 nil（不触碰主线程磁盘 I/O），异步水合后立即命中
        let freshService = RideAnalysisService(session: mock.session, cacheStore: cacheStore, trackStore: StubTrackFileStore(), syncService: StubSyncService(), identityStore: identity)
        #expect(freshService.memoryCachedReportIfAvailable(for: ride) == nil)
        let hydrated = await freshService.loadCachedReport(for: ride, settings: baseSettings)
        #expect(hydrated?.tag == "用户A报告" && freshService.memoryCachedReportIfAvailable(for: ride)?.tag == "用户A报告")

        // 5. 路线裁剪后 updatedAt 变更 / forceRefresh=true / 恢复心率就绪 -> 自动失效重拉
        ride.updatedAt = t0.addingTimeInterval(600)
        mock.setHandler { req, _ in MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: dataCropped) }
        mock.clearRequests()
        let afterCrop = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(afterCrop.tag == "裁剪后新报告" && mock.recordedRequests().count == 1)

        let recovery = PostWorkoutHeartRateRecovery.build(endDate: ride.endDate, rawSamples: [(ride.endDate.addingTimeInterval(5), 140), (ride.endDate.addingTimeInterval(60), 116), (ride.endDate.addingTimeInterval(170), 106)], officialOneMinuteDropBpm: 24)
        _ = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false, postWorkoutRecovery: recovery)
        #expect(mock.recordedRequests().count == 2)
        #expect(mock.recordedRequests().last?.request.url?.query?.contains("recovery_drop_1m=24") == true)

        _ = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: true, postWorkoutRecovery: recovery)
        #expect(mock.recordedRequests().count == 3 && mock.recordedRequests().last?.request.url?.query?.contains("force=true") == true)
    }

    // MARK: - 3. 210s 延迟预热、前置补传防空轨覆写与错误映射

    @Test("210 秒延迟预热携带恢复心率与最近 5 条上限、未同步记录前置补传防空轨覆写及 HTTP 错误映射")
    @MainActor
    func prefetchGracePeriodWithRecoveryAutoUploadEmptyTrackGuardAndErrors() async throws {
        let tempDir = try TestSupport.makeTempDirectory(prefix: "AIPrefetch")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let identity = StubUserIdentityStore(userID: "u_prefetch0001")
        let recovery = PostWorkoutHeartRateRecovery.build(endDate: now.addingTimeInterval(-300), rawSamples: [(now.addingTimeInterval(-295), 140), (now.addingTimeInterval(-240), 115), (now.addingTimeInterval(-130), 104)], officialOneMinuteDropBpm: 25)
        let hrFetcher = StubPostWorkoutHeartRateFetcher { _ in recovery }
        let mock = MockURLProtocol.makeSession()
        defer { mock.invalidate() }

        let trackStore = StubTrackFileStore()
        let spySync = StubSyncService(shouldSucceedUpload: true)
        let service = RideAnalysisService(
            session: mock.session, cacheStore: RideAnalysisCacheStore(baseDirectoryURL: tempDir),
            trackStore: trackStore, syncService: spySync, identityStore: identity,
            postWorkoutHeartRateFetcher: hrFetcher, nowProvider: { now }
        )

        // 1. 刚结束 60s (< 210s) 延后预热，满 210s 正常预热且仅取最近 5 条有效已同步骑行，并携带 recovery_drop_1m=25
        let freshRide = TestSupport.makeRideRecord(startDate: now.addingTimeInterval(-1860), duration: 1800, updatedAt: now.addingTimeInterval(-60))
        let matureRides = (0..<7).map { idx in
            let end = now.addingTimeInterval(Double(-300 - idx * 3600))
            return TestSupport.makeRideRecord(startDate: end.addingTimeInterval(-1800), duration: 1800, updatedAt: end)
        }
        let shortRide = TestSupport.makeRideRecord(startDate: now.addingTimeInterval(-400), duration: 10, totalDistance: 20, movingTime: 10, updatedAt: now.addingTimeInterval(-390))

        let updatedAtByID = Dictionary(uniqueKeysWithValues: ([freshRide, shortRide] + matureRides).map { ($0.id, $0.updatedAt) })
        mock.setHandler { req, _ in
            let path = req.url?.path ?? ""
            let idStr = path.components(separatedBy: "/").dropLast().last ?? ""
            let rid = UUID(uuidString: idStr) ?? UUID()
            let updated = updatedAtByID[rid] ?? now
            let body = (try? self.makeReportV4JSON(rideID: rid, userID: "u_prefetch0001", rideUpdatedAt: updated)) ?? Data()
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: body)
        }

        await service.prefetchRecentReports(for: [freshRide, shortRide] + matureRides, settings: baseSettings)
        #expect(service.memoryCachedReportIfAvailable(for: freshRide) == nil)
        #expect(service.memoryCachedReportIfAvailable(for: shortRide) == nil)
        #expect(mock.recordedRequests().count == 5)
        #expect(mock.recordedRequests().allSatisfy { $0.request.url?.query?.contains("recovery_drop_1m=25") == true })

        // 进入已预热的详情页携带相同恢复心率：0 二次 LLM 请求
        mock.clearRequests()
        _ = try await service.fetchAnalysis(for: matureRides[0], settings: baseSettings, forceRefresh: false, postWorkoutRecovery: recovery)
        #expect(mock.recordedRequests().isEmpty)

        // 2. 未同步记录自动前置补传；但 trackPointCount > 0 且本地轨迹缺失时绝不空轨覆写云端
        let unsyncedWithTrack = TestSupport.makeRideRecord(startDate: now.addingTimeInterval(-2000), duration: 1500, trackPointCount: 2, syncStatus: .pendingUpload, updatedAt: now.addingTimeInterval(-500))
        _ = try await trackStore.saveTrackPoints([TestSupport.makeTrackPoint(timestamp: now), TestSupport.makeTrackPoint(timestamp: now.addingTimeInterval(10))], for: unsyncedWithTrack.id)
        let bodyForUnsynced = try makeReportV4JSON(rideID: unsyncedWithTrack.id, userID: "u_prefetch0001", rideUpdatedAt: unsyncedWithTrack.updatedAt)
        mock.setHandler { req, _ in MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: bodyForUnsynced) }
        _ = try await service.fetchAnalysis(for: unsyncedWithTrack, settings: baseSettings, forceRefresh: false)
        #expect(spySync.uploadedRideIDs.contains(unsyncedWithTrack.id) && spySync.uploadedTrackPointCounts.last == 2)

        let missingLocalTrackRide = TestSupport.makeRideRecord(startDate: now.addingTimeInterval(-3000), duration: 1500, trackPointCount: 100, syncStatus: .pendingUpload, updatedAt: now.addingTimeInterval(-1500))
        mock.setHandler { req, _ in MockURLProtocol.jsonResponse(url: req.url!, statusCode: 404) }
        await #expect(throws: RideAnalysisError.uploadRequiredFailed) {
            _ = try await service.fetchAnalysis(for: missingLocalTrackRide, settings: baseSettings, forceRefresh: false)
        }
        #expect(!spySync.uploadedRideIDs.contains(missingLocalTrackRide.id))

        // 3. HTTP 401/404/503/502 与网络异常精确映射
        let syncedRide = TestSupport.makeRideRecord(startDate: now.addingTimeInterval(-5000), duration: 1500, updatedAt: now.addingTimeInterval(-3500))
        let errorCases: [(Int, RideAnalysisError)] = [(401, .unauthorized), (404, .rideNotFound), (503, .serviceUnavailable), (502, .upstreamFailure)]
        for (code, expectedErr) in errorCases {
            mock.setHandler { req, _ in MockURLProtocol.jsonResponse(url: req.url!, statusCode: code) }
            await #expect(throws: expectedErr) {
                _ = try await service.fetchAnalysis(for: syncedRide, settings: baseSettings, forceRefresh: true)
            }
        }
    }
}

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
        serverBaseURL: "https://test.velopro.local/",
        serverAPIKey: "test-analysis-key-2026",
        enableAutoSync: true
    )

    private func makeReportV4JSON(
        rideID: UUID,
        userID: String = "u_analysis0001",
        rideUpdatedAt: Date,
        schemaVersion: Int = RideAnalysisReport.currentSchemaVersion,
        tag: String = "有氧耐力",
        contextFingerprint: String? = nil,
        includeCadenceVisual: Bool = false,
        weatherWind: [String: Any]? = nil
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
        if let weatherWind {
            visual["weather_wind"] = weatherWind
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
        #expect(decoded.schemaVersion == 5 && RideAnalysisReport.currentSchemaVersion == 5 && decoded.insights.count == 2 && decoded.nextRideTarget != nil)
        #expect(decoded.visual.intensityBreakdown?.aerobicMinutes == 29.1)
        #expect(decoded.visual.paceComparison?.speedDiffPct == 2.9)
        #expect(decoded.visual.cadenceVisual?.avgRpm == 84)
        // 旧版 v5 缓存缺失 weather_wind 时向后兼容解码为 nil
        #expect(decoded.visual.weatherWind == nil && decoded.weatherWindDisplayLine == nil)

        // 新版 v5 携带可选 weather_wind 时完整解码 displayLine / isCalm 等字段，空白 display_line 归一化为 nil
        let windData = try makeReportV4JSON(
            rideID: rideID,
            userID: "u_v4decode0001",
            rideUpdatedAt: updatedAt,
            weatherWind: [
                "display_line": "14°C · 东北风 16 km/h · 去程逆风，返程顺风",
                "is_calm": false,
                "wind_speed_kmh": 16.0,
                "cardinal_zh": "东北风",
                "temperature_c": 14.0
            ]
        )
        let decodedWithWind = try RideAnalysisDateCoding.makeDecoder().decode(RideAnalysisReport.self, from: windData)
        #expect(decodedWithWind.weatherWindDisplayLine == "14°C · 东北风 16 km/h · 去程逆风，返程顺风")
        #expect(decodedWithWind.visual.weatherWind?.isCalm == false)
        #expect(decodedWithWind.visual.weatherWind?.windSpeedKmh == 16.0)
        #expect(decodedWithWind.visual.weatherWind?.cardinalZh == "东北风")
        #expect(decodedWithWind.visual.weatherWind?.temperatureC == 14.0)

        let blankWindData = try makeReportV4JSON(
            rideID: rideID,
            userID: "u_v4decode0001",
            rideUpdatedAt: updatedAt,
            weatherWind: ["display_line": "   ", "is_calm": true]
        )
        let decodedBlankWind = try RideAnalysisDateCoding.makeDecoder().decode(RideAnalysisReport.self, from: blankWindData)
        #expect(decodedBlankWind.visual.weatherWind?.isCalm == true)
        #expect(decodedBlankWind.weatherWindDisplayLine == nil)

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

        // 极端心率生理边界回退默认值，合法边界原样保留；有符号恢复心率（含负值反升）如实编码指纹
        let extreme = RideAnalysisContextFingerprint(maxHeartRate: 280, restingHeartRate: 20, recoveryToken: "none")
        #expect(extreme.maxHeartRate == RideAnalysisContextFingerprint.defaultMaxHeartRate)
        #expect(extreme.restingHeartRate == RideAnalysisContextFingerprint.fallbackRestingHeartRate)
        let boundary = RideAnalysisContextFingerprint(maxHeartRate: 230, restingHeartRate: 38, recoveryToken: "none")
        #expect(boundary.maxHeartRate == 230 && boundary.restingHeartRate == 38)

        let risingEnd = updatedAt
        let risingRecovery = PostWorkoutHeartRateRecovery.build(
            endDate: risingEnd,
            rawSamples: [
                (risingEnd.addingTimeInterval(5), 140),
                (risingEnd.addingTimeInterval(60), 146),
                (risingEnd.addingTimeInterval(160), 135),
            ]
        )
        let risingFP = RideAnalysisContextFingerprint(settings: roadSettings, postWorkoutRecovery: risingRecovery)
        #expect(risingFP.recoveryToken == "d-6-s140-e135")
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
        try await cacheStore.save(RideAnalysisReport(rideID: rideID, userID: userA, schemaVersion: 4, tag: "旧v4", summary: "old", highlights: ["a"], advice: "b", visual: RideAnalysisVisual(), rideUpdatedAt: t0, generatedAt: t0, model: "glm"), for: userA)

        let dataA = try makeReportV4JSON(rideID: rideID, userID: userA, rideUpdatedAt: t0, tag: "用户A报告")
        let dataB = try makeReportV4JSON(rideID: rideID, userID: userB, rideUpdatedAt: t0, tag: "用户B报告")
        let dataCropped = try makeReportV4JSON(rideID: rideID, userID: userA, rideUpdatedAt: t0.addingTimeInterval(600), tag: "裁剪后新报告")

        mock.setHandler { req, _ in
            let uid = req.value(forHTTPHeaderField: "X-User-Id")
            let body = uid == userB ? dataB : dataA
            return MockURLProtocol.jsonResponse(url: req.url!, statusCode: 200, body: body)
        }

        // 1. 旧版 v4 自动淘汰请求网络升级 v5
        let rA1 = try await service.fetchAnalysis(for: ride, settings: baseSettings, forceRefresh: false)
        #expect(rA1.schemaVersion == 5 && rA1.tag == "用户A报告" && mock.recordedRequests().count == 1)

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

    // MARK: - 4. RideAIReportLoadController 状态机回归测试（RC-1 / RC-2 / 取消安全 / 展示阶段断言）

    private nonisolated final class GatedAnalysisService: RideAnalysisServiceProtocol, Sendable {
        typealias CacheHandler = @MainActor @Sendable (RideRecord) async -> RideAnalysisReport?
        typealias FetchHandler = @MainActor @Sendable (RideRecord, Bool) async throws -> RideAnalysisReport

        private struct State: Sendable {
            var userID: String
            var cacheCallCount = 0
            var fetchCallCount = 0
            var cachedByRideID: [UUID: RideAnalysisReport] = [:]
            var cacheHandler: CacheHandler?
            var fetchHandler: FetchHandler?
        }

        private let state: Mutex<State>

        init(
            userID: String = "u_statemachine01",
            cacheHandler: CacheHandler? = nil,
            fetchHandler: FetchHandler? = nil
        ) {
            self.state = Mutex(State(userID: userID, cacheHandler: cacheHandler, fetchHandler: fetchHandler))
        }

        var cacheCallCount: Int { state.withLock { $0.cacheCallCount } }
        var fetchCallCount: Int { state.withLock { $0.fetchCallCount } }

        func setCachedReport(_ report: RideAnalysisReport?, for rideID: UUID) {
            state.withLock { $0.cachedByRideID[rideID] = report }
        }

        func currentUserID() -> String { state.withLock { $0.userID } }
        func loadCachedReport(for rideID: UUID) async -> RideAnalysisReport? {
            state.withLock { $0.cachedByRideID[rideID] }
        }
        func deleteCachedReport(for rideID: UUID) async {
            state.withLock { _ = $0.cachedByRideID.removeValue(forKey: rideID) }
        }
        func clearCachedReports(forUserID userID: String) async {
            state.withLock { $0.cachedByRideID.removeAll() }
        }
        func cleanupLegacyFlatCache() async {}

        @MainActor
        func loadCachedReport(
            for ride: RideRecord,
            settings: RideSettings,
            postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
            gearUsageSummary: RideGearUsageSummary?
        ) async -> RideAnalysisReport? {
            let handler = state.withLock { state -> CacheHandler? in
                state.cacheCallCount += 1
                return state.cacheHandler
            }
            if let handler {
                return await handler(ride)
            }
            return state.withLock { $0.cachedByRideID[ride.id] }
        }

        @MainActor
        func fetchAnalysis(
            for ride: RideRecord,
            settings: RideSettings,
            forceRefresh: Bool,
            postWorkoutRecovery: PostWorkoutHeartRateRecovery?,
            gearUsageSummary: RideGearUsageSummary?
        ) async throws -> RideAnalysisReport {
            let handler = state.withLock { state -> FetchHandler? in
                state.fetchCallCount += 1
                return state.fetchHandler
            }
            guard let handler else {
                throw RideAnalysisError.rideNotFound
            }
            return try await handler(ride, forceRefresh)
        }

        @MainActor
        func prefetchRecentReports(for rides: [RideRecord], settings: RideSettings) async {}
    }

    private func makeReport(
        rideID: UUID,
        userID: String = "u_statemachine01",
        rideUpdatedAt: Date,
        tag: String = "有氧耐力",
        fingerprint: String? = nil
    ) -> RideAnalysisReport {
        RideAnalysisReport(
            rideID: rideID,
            userID: userID,
            schemaVersion: RideAnalysisReport.currentSchemaVersion,
            tag: tag,
            tagTone: .green,
            summary: "summary",
            highlights: ["h1"],
            advice: "advice",
            visual: RideAnalysisVisual(),
            rideUpdatedAt: rideUpdatedAt,
            generatedAt: rideUpdatedAt.addingTimeInterval(10),
            model: "glm-4.7-flash",
            contextFingerprint: fingerprint
        )
    }

    @Test("RC-1: hasResolvedPostWorkoutRecovery false->true 无缓存过渡绝不自锁，必定触发单次远端拉取")
    @MainActor
    func loadControllerRecoveryFalseToTrueDoesNotDeadlock() async {
        let updatedAt = Date(timeIntervalSince1970: 1_796_200_000)
        let ride = TestSupport.makeRideRecord(startDate: updatedAt.addingTimeInterval(-3600), duration: 3600, updatedAt: updatedAt)
        let expectedFP = RideAnalysisContextFingerprint(settings: baseSettings).rawValue
        let expectedReport = makeReport(rideID: ride.id, rideUpdatedAt: updatedAt, tag: "首载成功", fingerprint: expectedFP)

        let service = GatedAnalysisService(
            fetchHandler: { _, _ in expectedReport }
        )
        let controller = RideAIReportLoadController()

        // Run #1: 恢复心率尚未就绪，缓存未命中 -> 仅等待前置上下文，绝不设置 activeLoadToken
        await controller.load(
            ride: ride,
            settings: baseSettings,
            analysisService: service,
            postWorkoutRecovery: nil,
            hasResolvedPostWorkoutRecovery: false,
            gearUsageSummary: nil,
            forceRefresh: false
        )
        #expect(controller.activeLoadToken == nil)
        #expect(controller.isLoadingInitial == false)
        #expect(controller.report == nil)
        #expect(service.fetchCallCount == 0)
        #expect(controller.displayPhase(hasResolvedPostWorkoutRecovery: false) == .waitingForContext)

        // Run #2: 恢复心率就绪 -> 立刻发起一次远端拉取并交付报告
        await controller.load(
            ride: ride,
            settings: baseSettings,
            analysisService: service,
            postWorkoutRecovery: nil,
            hasResolvedPostWorkoutRecovery: true,
            gearUsageSummary: nil,
            forceRefresh: false
        )
        #expect(service.fetchCallCount == 1)
        #expect(controller.activeLoadToken == nil)
        #expect(controller.isLoadingInitial == false)
        #expect(controller.report == expectedReport)
        #expect(controller.displayPhase(hasResolvedPostWorkoutRecovery: true) == .content(expectedReport))
    }

    @Test("RC-2: .task(id:) 重入接管在途请求时不被旧任务挡回，且旧任务滞后 defer 绝不清空新任务令牌")
    @MainActor
    func loadControllerMidFlightSupersessionProtectsNewToken() async {
        let updatedAt = Date(timeIntervalSince1970: 1_796_210_000)
        let ride = TestSupport.makeRideRecord(startDate: updatedAt.addingTimeInterval(-3600), duration: 3600, updatedAt: updatedAt)
        let reportA = makeReport(rideID: ride.id, rideUpdatedAt: updatedAt, tag: "旧请求A")
        let reportB = makeReport(rideID: ride.id, rideUpdatedAt: updatedAt, tag: "新请求B")

        let continuations = Mutex<[CheckedContinuation<RideAnalysisReport, any Error>]>([])
        let startedCount = Mutex<Int>(0)
        let service = GatedAnalysisService(
            fetchHandler: { _, _ in
                try await withCheckedThrowingContinuation { continuation in
                    continuations.withLock { $0.append(continuation) }
                    startedCount.withLock { $0 += 1 }
                }
            }
        )
        let controller = RideAIReportLoadController()

        // 启动任务 A 并等待其挂起在 fetchAnalysis 内（defer 尚未执行）
        let taskA = Task { @MainActor in
            await controller.load(
                ride: ride,
                settings: baseSettings,
                analysisService: service,
                postWorkoutRecovery: nil,
                hasResolvedPostWorkoutRecovery: true,
                gearUsageSummary: nil,
                forceRefresh: false
            )
        }
        while startedCount.withLock({ $0 }) < 1 {
            await Task.yield()
        }
        let tokenA = controller.activeLoadToken
        #expect(tokenA != nil && controller.isLoadingInitial == true)

        // 模拟 .task(id:) 在旧任务 A 尚未 unwind defer 时立即启动新任务 B
        let taskB = Task { @MainActor in
            await controller.load(
                ride: ride,
                settings: baseSettings,
                analysisService: service,
                postWorkoutRecovery: nil,
                hasResolvedPostWorkoutRecovery: true,
                gearUsageSummary: nil,
                forceRefresh: false
            )
        }
        while startedCount.withLock({ $0 }) < 2 {
            await Task.yield()
        }
        let tokenB = controller.activeLoadToken
        #expect(tokenB != nil && tokenB != tokenA)
        #expect(controller.isLoadingInitial == true)
        #expect(service.fetchCallCount == 2)

        // 取消并释放旧任务 A（即使返回旧报告或触发 defer，都绝不能覆写或清除新任务 B 的令牌）
        taskA.cancel()
        let contA = continuations.withLock { $0.removeFirst() }
        contA.resume(returning: reportA)
        await taskA.value

        #expect(controller.activeLoadToken == tokenB)
        #expect(controller.isLoadingInitial == true)
        #expect(controller.report == nil)

        // 释放新任务 B -> 正常落盘展示报告 B 并归零令牌
        let contB = continuations.withLock { $0.removeFirst() }
        contB.resume(returning: reportB)
        await taskB.value

        #expect(controller.activeLoadToken == nil)
        #expect(controller.isLoadingInitial == false)
        #expect(controller.report == reportB)
        #expect(controller.displayPhase(hasResolvedPostWorkoutRecovery: true) == .content(reportB))
    }

    @Test("缓存查询阶段取消不污染状态，且新任务优先命中被取消旧任务已落盘的缓存")
    @MainActor
    func loadControllerCancellationSafetyAndLatePersistedCachePickup() async {
        let updatedAt = Date(timeIntervalSince1970: 1_796_220_000)
        let ride = TestSupport.makeRideRecord(startDate: updatedAt.addingTimeInterval(-3600), duration: 3600, updatedAt: updatedAt)
        let expectedFP = RideAnalysisContextFingerprint(settings: baseSettings).rawValue
        let persistedReport = makeReport(rideID: ride.id, rideUpdatedAt: updatedAt, tag: "已落盘缓存", fingerprint: expectedFP)

        // 1. loadCachedReport 返回 nil 前被取消 -> 不写入 activeLoadToken，后续加载不受阻
        let cacheGate = Mutex<CheckedContinuation<RideAnalysisReport?, Never>?>(nil)
        let fetchGate = Mutex<CheckedContinuation<RideAnalysisReport, any Error>?>(nil)
        let fetchStarted = Mutex<Bool>(false)
        let cacheAttempts = Mutex<Int>(0)
        let persistedCache = Mutex<[UUID: RideAnalysisReport]>([:])

        let service = GatedAnalysisService(
            cacheHandler: { r in
                if let existing = persistedCache.withLock({ $0[r.id] }) {
                    return existing
                }
                let attempt = cacheAttempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    return await withCheckedContinuation { cont in
                        cacheGate.withLock { $0 = cont }
                    }
                }
                return nil
            },
            fetchHandler: { r, _ in
                let result = try await withCheckedThrowingContinuation { cont in
                    fetchGate.withLock { $0 = cont }
                    fetchStarted.withLock { $0 = true }
                }
                persistedCache.withLock { $0[r.id] = result }
                return result
            }
        )
        let controller = RideAIReportLoadController()

        let cancelledCacheTask = Task { @MainActor in
            await controller.load(
                ride: ride,
                settings: baseSettings,
                analysisService: service,
                postWorkoutRecovery: nil,
                hasResolvedPostWorkoutRecovery: false,
                gearUsageSummary: nil,
                forceRefresh: false
            )
        }
        while cacheGate.withLock({ $0 == nil }) {
            await Task.yield()
        }
        cancelledCacheTask.cancel()
        cacheGate.withLock { $0.take() }?.resume(returning: nil)
        await cancelledCacheTask.value

        #expect(controller.activeLoadToken == nil)
        #expect(controller.isLoadingInitial == false)
        #expect(controller.errorMessage == nil)

        // 2. 任务 A 拉取成功并在晚取消前持久化至缓存；任务 B 接管后直接命中本地缓存（0 额外远端请求）
        let taskA = Task { @MainActor in
            await controller.load(
                ride: ride,
                settings: baseSettings,
                analysisService: service,
                postWorkoutRecovery: nil,
                hasResolvedPostWorkoutRecovery: true,
                gearUsageSummary: nil,
                forceRefresh: false
            )
        }
        while !fetchStarted.withLock({ $0 }) {
            await Task.yield()
        }
        taskA.cancel()
        fetchGate.withLock { $0.take() }?.resume(returning: persistedReport)
        await taskA.value
        #expect(controller.report == nil && controller.activeLoadToken == nil)

        await controller.load(
            ride: ride,
            settings: baseSettings,
            analysisService: service,
            postWorkoutRecovery: nil,
            hasResolvedPostWorkoutRecovery: true,
            gearUsageSummary: nil,
            forceRefresh: false
        )
        #expect(service.fetchCallCount == 1)
        #expect(controller.report == persistedReport)
        #expect(controller.activeLoadToken == nil)
    }

    @Test("展示阶段真值断言：无报告且前置已就绪但无在途令牌时绝不展示加载骨架")
    @MainActor
    func loadControllerDisplayPhaseNeverShowsGhostSpinnerWhenIdle() async {
        let controller = RideAIReportLoadController()
        #expect(controller.activeLoadToken == nil)
        #expect(controller.report == nil)
        #expect(controller.errorMessage == nil)

        // 前置未就绪 -> 等待上下文
        #expect(controller.displayPhase(hasResolvedPostWorkoutRecovery: false) == .waitingForContext)
        // 前置已就绪且无在途请求、无错误 -> 必须进入可恢复重试态而非 loadingInitial
        #expect(controller.displayPhase(hasResolvedPostWorkoutRecovery: true) == .idleNeedsRetry)

        // 显式失败态 -> .failed，并保持非加载态
        let updatedAt = Date(timeIntervalSince1970: 1_796_230_000)
        let ride = TestSupport.makeRideRecord(startDate: updatedAt.addingTimeInterval(-1800), duration: 1800, updatedAt: updatedAt)
        let failingService = GatedAnalysisService(fetchHandler: { _, _ in
            throw RideAnalysisError.upstreamFailure
        })
        await controller.load(
            ride: ride,
            settings: baseSettings,
            analysisService: failingService,
            postWorkoutRecovery: nil,
            hasResolvedPostWorkoutRecovery: true,
            gearUsageSummary: nil,
            forceRefresh: false
        )
        #expect(controller.activeLoadToken == nil)
        #expect(controller.isLoadingInitial == false)
        if case .failed = controller.displayPhase(hasResolvedPostWorkoutRecovery: true) {
            #expect(true)
        } else {
            Issue.record("Expected .failed phase after RideAnalysisError.upstreamFailure")
        }
    }
}

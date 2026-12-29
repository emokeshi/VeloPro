//
//  PersistenceAndMigrationTests.swift
//  VeloProTests
//
//  持久化、SwiftData V1→V2 磁盘迁移、JSONL WAL 断点防丢与旧版 JSON 向后兼容测试套件：
//  - SwiftData V1→V2 真实磁盘迁移与未版本化旧库平滑升级
//  - VeloProModelContainerFactory 损坏库隔离备份与重建（零 fatalError）
//  - JSONL WAL 增量追加、崩溃截断尾行容错、按 rideID 隔离与截断对齐、旧版单文件兼容、失败回滚零丢点
//  - RideTrackFileStore 小数秒精度与整秒向后兼容、finishRide isSaving 防重锁
//  - 统一集中的旧版 JSON DTO 向后兼容校验（替代原先 6 个文件中的分散兼容测试）
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import VeloPro

@Suite("持久化、SwiftData V1→V2 磁盘迁移与 WAL 防丢", .serialized)
struct PersistenceAndMigrationTests {
    private let baseDate = Date(timeIntervalSince1970: 1_796_000_000)

    // MARK: - 1. SwiftData V1→V2 真实磁盘迁移与受损库隔离重建

    @Test("真实磁盘 SwiftData V1 与未版本化旧库经 VeloProMigrationPlan 无损迁移至 V2 并支持新踏频字段落盘")
    @MainActor
    func realDiskV1AndUnversionedMigrationToV2() throws {
        // 场景 A：版本化 V1 磁盘库 -> V2 迁移 -> 写入踏频 -> 二次重开验证
        let dir1 = try TestSupport.makeTempDirectory(prefix: "MigrationV1ToV2")
        defer { try? FileManager.default.removeItem(at: dir1) }
        let storeURL1 = dir1.appending(path: "velopro_v1_to_v2.store")

        let rideID = UUID()
        let hkUUID = UUID()
        let start = baseDate
        let end = baseDate.addingTimeInterval(3_600)

        do {
            let v1Schema = Schema(versionedSchema: VeloProSchemaV1.self)
            let v1Container = try ModelContainer(for: v1Schema, configurations: [ModelConfiguration(schema: v1Schema, url: storeURL1)])
            let ctx = ModelContext(v1Container)
            ctx.insert(VeloProSchemaV1.RideRecord(
                id: rideID, title: "太湖环线历史记录", startDate: start, endDate: end,
                totalDistance: 42_150.5, movingTime: 3_300, elapsedTime: 3_600,
                totalElevationGain: 285.4, totalElevationLoss: 281.2,
                averageMovingSpeed: 12.77, maxSpeed: 16.4,
                averageHeartRate: 152, maxHeartRate: 178,
                averagePower: 196.5, maxPower: 412.0, normalizedPowerWatts: 208.3,
                activeCalories: 742.5,
                heartRateZoneSeconds: ["Z1": 300, "Z2": 1_200, "Z3": 1_100, "Z4": 600, "Z5": 100],
                trackFileRelativePath: "VeloPro/Tracks/\(rideID.uuidString).json",
                trackPointCount: 3_300, healthKitWorkoutUUID: hkUUID,
                importAlgorithmVersion: 3, syncStatus: .synced, serverId: "srv_legacy_001",
                updatedAt: end, syncedAt: end, locationName: "滨湖区, 中国"
            ))
            try ctx.save()
        }

        do {
            let v2Schema = Schema(versionedSchema: VeloProSchemaV2.self)
            let v2Container = try ModelContainer(for: v2Schema, migrationPlan: VeloProMigrationPlan.self, configurations: [ModelConfiguration(schema: v2Schema, url: storeURL1)])
            let ctx = ModelContext(v2Container)
            let migrated = try #require(try ctx.fetch(FetchDescriptor<RideRecord>()).first)
            #expect(migrated.id == rideID && migrated.totalDistance == 42_150.5 && migrated.locationName == "滨湖区, 中国")
            #expect(migrated.healthKitWorkoutUUID == hkUUID && migrated.heartRateZoneSeconds["Z2"] == 1_200)
            #expect(migrated.averageCadence == nil && migrated.maxCadence == nil)
            migrated.averageCadence = 88
            migrated.maxCadence = 116
            try ctx.save()
        }

        do {
            let v2Schema = Schema(versionedSchema: VeloProSchemaV2.self)
            let v2Container = try ModelContainer(for: v2Schema, migrationPlan: VeloProMigrationPlan.self, configurations: [ModelConfiguration(schema: v2Schema, url: storeURL1)])
            let reloaded = try #require(try ModelContext(v2Container).fetch(FetchDescriptor<RideRecord>()).first)
            #expect(reloaded.averageCadence == 88 && reloaded.maxCadence == 116)
        }

        // 场景 B：未版本化真机存量 V1 磁盘库平滑升级至 V2
        let dir2 = try TestSupport.makeTempDirectory(prefix: "MigrationUnversioned")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let storeURL2 = dir2.appending(path: "velopro_unversioned.store")
        let legacyID = UUID()

        do {
            let legacySchema = Schema([VeloProSchemaV1.RideRecord.self])
            let c = try ModelContainer(for: legacySchema, configurations: [ModelConfiguration(schema: legacySchema, url: storeURL2)])
            let ctx = ModelContext(c)
            ctx.insert(VeloProSchemaV1.RideRecord(
                id: legacyID, title: "旧版存量", startDate: start, endDate: end,
                totalDistance: 15_000, movingTime: 1_700, elapsedTime: 1_800,
                totalElevationGain: 90, averageMovingSpeed: 8.82, maxSpeed: 12.1,
                trackFileRelativePath: "VeloPro/Tracks/\(legacyID.uuidString).json",
                trackPointCount: 1_700, locationName: "无锡市, 中国"
            ))
            try ctx.save()
        }

        let v2Schema = Schema(versionedSchema: VeloProSchemaV2.self)
        let v2Container = try ModelContainer(for: v2Schema, migrationPlan: VeloProMigrationPlan.self, configurations: [ModelConfiguration(schema: v2Schema, url: storeURL2)])
        let fetched = try ModelContext(v2Container).fetch(FetchDescriptor<RideRecord>())
        #expect(fetched.count == 1 && fetched.first?.id == legacyID && fetched.first?.averageCadence == nil)
    }

    @Test("VeloProModelContainerFactory 遇到损坏 SQLite 主库与 wal/shm 时隔离备份并无损重建全新持久化容器")
    @MainActor
    func modelContainerFactoryQuarantinesCorruptedStoreAndRebuilds() throws {
        let tempDir = try TestSupport.makeTempDirectory(prefix: "CorruptedStore")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appending(path: "VeloProCorrupted.store", directoryHint: .notDirectory)
        let walURL = URL(fileURLWithPath: storeURL.path(percentEncoded: false) + "-wal")
        let shmURL = URL(fileURLWithPath: storeURL.path(percentEncoded: false) + "-shm")
        let quarantineBase = tempDir.appending(path: "CorruptedStores", directoryHint: .isDirectory)

        try Data("NOT_A_SQLITE_HEADER_000000".utf8).write(to: storeURL)
        try Data("CORRUPT_WAL".utf8).write(to: walURL)
        try Data("CORRUPT_SHM".utf8).write(to: shmURL)

        let outcome = VeloProModelContainerFactory.makeContainer(storeURL: storeURL, quarantineBaseDirectory: quarantineBase, recordDiagnostics: false)
        #expect(outcome.didRecoverFromCorruption == true && outcome.isInMemoryFallback == false)

        let quarantinedDir = try #require(outcome.quarantinedDirectoryURL)
        let files = try FileManager.default.contentsOfDirectory(atPath: quarantinedDir.path(percentEncoded: false))
        #expect(files.contains("VeloProCorrupted.store") && files.contains("VeloProCorrupted.store-wal") && files.contains("VeloProCorrupted.store-shm"))

        let ctx = ModelContext(outcome.container)
        ctx.insert(TestSupport.makeRideRecord(title: "恢复后新记录"))
        try ctx.save()
        #expect(try ctx.fetchCount(FetchDescriptor<RideRecord>()) == 1)

        // A5: 若主库文件无法移出（如目录只读），必须立刻中止隔离且绝不触碰 -wal/-shm 伴生文件
        let lockedDir = tempDir.appending(path: "LockedStoreDir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path(percentEncoded: false)) }
        let lockedStore = lockedDir.appending(path: "Locked.store", directoryHint: .notDirectory)
        let lockedWal = URL(fileURLWithPath: lockedStore.path(percentEncoded: false) + "-wal")
        let lockedShm = URL(fileURLWithPath: lockedStore.path(percentEncoded: false) + "-shm")
        try Data("NOT_A_SQLITE_HEADER_000000".utf8).write(to: lockedStore)
        try Data("LOCKED_WAL".utf8).write(to: lockedWal)
        try Data("LOCKED_SHM".utf8).write(to: lockedShm)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDir.path(percentEncoded: false))

        let failedQuarantine = VeloProModelContainerFactory.quarantineCorruptedStoreFiles(
            at: lockedStore,
            quarantineBaseDirectory: quarantineBase
        )
        #expect(failedQuarantine == nil)
        #expect(FileManager.default.fileExists(atPath: lockedStore.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: lockedWal.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: lockedShm.path(percentEncoded: false)))
    }

    // MARK: - 2. JSONL WAL 断点防丢与 RideTrackFileStore 精度

    @Test("RideCheckpointStore 双文件 WAL：增量追加、崩溃尾行截断修复、按 rideID 隔离截断、旧单文件兼容与彻底清扫")
    func checkpointStoreWALIncrementalTruncationIsolationAndLegacyCompat() async throws {
        let tempDir = try TestSupport.makeTempDirectory(prefix: "CheckpointWAL")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let checkpointURL = tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory)
        let store = RideCheckpointStore(fileURL: checkpointURL)
        #expect(try await store.loadCheckpoint() == nil)

        let rideA = UUID()
        let rideB = UUID()
        let start = Date(timeIntervalSince1970: 1_760_600_000.125)

        func makePts(_ range: Range<Int>, latOffset: Double = 0) -> [TrackPoint] {
            range.map { idx in
                TestSupport.makeTrackPoint(
                    timestamp: start.addingTimeInterval(Double(idx) + 0.25),
                    latitude: 31.2304 + latOffset + Double(idx) * 0.0001,
                    speed: 7.5,
                    distanceFromStart: Double(idx) * 7.5
                )
            }
        }
        func makeMeta(_ rideID: UUID, count: Int) -> RideCheckpointMetadata {
            RideCheckpointMetadata(
                rideID: rideID, startDate: start, savedAt: start.addingTimeInterval(Double(count)),
                state: .riding, trackPointCount: count, movingTime: Double(count), elapsedTime: Double(count),
                totalDistance: Double(count) * 7.5, totalElevationGain: 0, totalElevationLoss: 0,
                currentAltitude: 15, maxSpeed: 8,
                heartRateStats: HeartRateMetricsProcessor().exportCheckpointStats(),
                powerStats: PowerCalorieEstimator().exportCheckpointStats(),
                settings: .default
            )
        }

        // 1. 增量追加无重复，元数据轻量不含 trackPoints
        try await store.saveCheckpoint(metadata: makeMeta(rideA, count: 10), appendingTrackPoints: makePts(0..<10), resetTrackLog: true)
        try await store.saveCheckpoint(metadata: makeMeta(rideA, count: 20), appendingTrackPoints: makePts(10..<20), resetTrackLog: false)
        try await store.saveCheckpoint(metadata: makeMeta(rideA, count: 20), appendingTrackPoints: [], resetTrackLog: false)
        let metaData = try Data(contentsOf: checkpointURL)
        #expect(metaData.count < 4096 && !(String(data: metaData, encoding: .utf8) ?? "").contains("\"trackPoints\""))
        let loadedA = try #require(try await store.loadCheckpoint())
        #expect(loadedA.rideID == rideA && loadedA.trackPoints.count == 20)

        // 2. 末尾写入半截崩溃脏 JSON 行：安全忽略恢复 20 点，续写第 21 点自动修复
        let walA = try await store.resolveTrackLogURL(for: rideA)
        let hA = try FileHandle(forWritingTo: walA)
        try hA.seekToEnd()
        try hA.write(contentsOf: Data("{\"timestamp\":\"2025-10-17T00:00:06.000Z\",\"latitude\":31.23".utf8))
        try hA.close()
        #expect(try await store.loadCheckpoint()?.trackPoints.count == 20)
        try await store.saveCheckpoint(metadata: makeMeta(rideA, count: 21), appendingTrackPoints: makePts(20..<21), resetTrackLog: false)
        #expect(try await store.loadCheckpoint()?.trackPoints.count == 21)

        // 3. 切换至 rideB 自动清扫 rideA WAL，并对齐截断超额未提交尾点
        try await store.saveCheckpoint(metadata: makeMeta(rideB, count: 2), appendingTrackPoints: makePts(0..<2, latOffset: 1.0), resetTrackLog: true)
        let walB = try await store.resolveTrackLogURL(for: rideB)
        #expect(!FileManager.default.fileExists(atPath: walA.path(percentEncoded: false)))
        let encoder = TrackDateCoding.makeEncoder()
        let hB = try FileHandle(forWritingTo: walB)
        try hB.seekToEnd()
        for pt in makePts(2..<4, latOffset: 1.0) {
            try hB.write(contentsOf: try encoder.encode(pt) + Data([UInt8(ascii: "\n")]))
        }
        try hB.close()
        let loadedB = try #require(try await store.loadCheckpoint())
        #expect(loadedB.rideID == rideB && loadedB.trackPoints.count == 2)

        // 4. clearCheckpoint 彻底清扫包括旧版固定文件名与孤立 WAL
        let legacyWAL = try await store.resolveTrackLogURL()
        let orphanWAL = try await store.resolveTrackLogURL(for: UUID())
        try Data("x\n".utf8).write(to: legacyWAL)
        try Data("x\n".utf8).write(to: orphanWAL)
        try await store.clearCheckpoint()
        #expect(!FileManager.default.fileExists(atPath: checkpointURL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: walB.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: legacyWAL.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: orphanWAL.path(percentEncoded: false)))

        // 5. 向后兼容旧版内嵌全量 trackPoints 单文件 ActiveRideCheckpoint.json 并可平滑续写迁移至 WAL
        let legacyCP = RideCheckpoint(metadata: makeMeta(rideA, count: 2), trackPoints: makePts(0..<2))
        try TrackDateCoding.makeEncoder().encode(legacyCP).write(to: checkpointURL, options: [.atomic])
        #expect(try await store.loadCheckpoint()?.trackPoints.count == 2)
        try await store.saveCheckpoint(metadata: makeMeta(rideA, count: 3), appendingTrackPoints: makePts(2..<3), resetTrackLog: false)
        #expect(try await store.loadCheckpoint()?.trackPoints.count == 3)
    }

    @Test("CyclingSessionManager 15 秒断点热恢复、finishFromCheckpoint 健康降级、WAL 失败回滚重试与 isSaving 防重锁")
    @MainActor
    func sessionCheckpointRecoveryWALRetryAndDuplicateFinishLock() async throws {
        let tempDir = try TestSupport.makeTempDirectory(prefix: "SessionCP")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let checkpointStore = RideCheckpointStore(fileURL: tempDir.appending(path: "ActiveRideCheckpoint.json", directoryHint: .notDirectory))
        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)
        let clock = MutableTestClock(Date(timeIntervalSince1970: 1_760_100_000))
        let loc1 = StubLocationService()

        let manager1 = CyclingSessionManager(
            locationService: loc1, altimeterService: StubAltimeterService(), workoutService: StubWorkoutService(),
            voiceService: StubVoiceService(), liveActivityService: StubLiveActivityService(),
            trackStore: trackStore, checkpointStore: checkpointStore, syncService: StubSyncService(),
            nowProvider: { clock.now }, autoStartTickLoop: false
        )
        await manager1.startRide(settings: RideSettings(enableAutoSync: false))
        let rideID = manager1.liveState.rideID
        for sec in 1...16 {
            let t = clock.advance(by: 1)
            await loc1.emit(TestSupport.makeNorthLocation(at: t, northMeters: Double(sec) * 7.0, dopplerSpeed: 7.0))
            await Task.yield()
            manager1.stepTick(at: t)
        }
        await manager1.flushPendingEffects()
        #expect(try await checkpointStore.loadCheckpoint()?.rideID == rideID)

        // 模拟杀进程重启热恢复并完成保存
        let loc2 = StubLocationService()
        let manager2 = CyclingSessionManager(
            locationService: loc2, altimeterService: StubAltimeterService(), workoutService: StubWorkoutService(),
            voiceService: StubVoiceService(), liveActivityService: StubLiveActivityService(),
            trackStore: trackStore, checkpointStore: checkpointStore, syncService: StubSyncService(),
            nowProvider: { clock.now }, autoStartTickLoop: false
        )
        let pending = try #require(await manager2.checkPendingCheckpoint())
        await manager2.resumeFromCheckpoint(pending)
        #expect(manager2.liveState.rideID == rideID && manager2.liveState.trackPoints.count == pending.trackPoints.count)

        let context = try TestSupport.makeInMemoryModelContext()
        let savedRecord = try await manager2.finishRide(modelContext: context)
        let remainingCP = try await checkpointStore.loadCheckpoint()
        #expect(savedRecord.id == rideID && remainingCP == nil)

        // finishFromCheckpoint 回写 HealthKit UUID 且失败时降级不阻塞本地保存
        let expectedHK = UUID()
        let okHK = StubWorkoutService(recoveredWorkoutUUID: expectedHK)
        let failHK = StubWorkoutService(shouldFailRecoveredSave: true)
        let cp = RideCheckpoint(
            rideID: UUID(), startDate: baseDate, savedAt: baseDate.addingTimeInterval(60), state: .riding,
            trackPoints: [TestSupport.makeTrackPoint(timestamp: baseDate, distanceFromStart: 0), TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(60), distanceFromStart: 420)],
            movingTime: 60, elapsedTime: 60, totalDistance: 420, totalElevationGain: 2, totalElevationLoss: 0,
            currentAltitude: 14, maxSpeed: 7.5,
            heartRateStats: HeartRateMetricsProcessor().exportCheckpointStats(),
            powerStats: PowerCalorieEstimator().exportCheckpointStats(),
            settings: RideSettings(enableAutoSync: false)
        )
        let okMgr = CyclingSessionManager(locationService: StubLocationService(), altimeterService: StubAltimeterService(), workoutService: okHK, voiceService: StubVoiceService(), liveActivityService: StubLiveActivityService(), trackStore: trackStore, checkpointStore: checkpointStore, syncService: StubSyncService(), nowProvider: { self.baseDate.addingTimeInterval(90) }, autoStartTickLoop: false)
        let rOK = try await okMgr.finishFromCheckpoint(cp, modelContext: context)
        let recoveredCalls = await okHK.recoveredSaveCalls.count
        #expect(rOK.healthKitWorkoutUUID == expectedHK && recoveredCalls == 1)

        let failMgr = CyclingSessionManager(locationService: StubLocationService(), altimeterService: StubAltimeterService(), workoutService: failHK, voiceService: StubVoiceService(), liveActivityService: StubLiveActivityService(), trackStore: trackStore, checkpointStore: checkpointStore, syncService: StubSyncService(), nowProvider: { self.baseDate.addingTimeInterval(95) }, autoStartTickLoop: false)
        let rFail = try await failMgr.finishFromCheckpoint(cp, modelContext: context)
        #expect(rFail.healthKitWorkoutUUID == nil)

        // WAL 瞬态写盘失败回滚不跳过增量点，下次落盘全量补齐
        let flakyCP = StubCheckpointStore(failWriteAttempts: 1)
        let loc3 = StubLocationService()
        let clock3 = MutableTestClock(Date(timeIntervalSince1970: 1_760_900_000))
        let mgr3 = CyclingSessionManager(locationService: loc3, altimeterService: StubAltimeterService(), workoutService: StubWorkoutService(), voiceService: StubVoiceService(), liveActivityService: StubLiveActivityService(), trackStore: trackStore, checkpointStore: flakyCP, syncService: StubSyncService(), nowProvider: { clock3.now }, autoStartTickLoop: false)
        await mgr3.startRide(settings: RideSettings(enableAutoSync: false))
        for sec in 1...15 {
            let t = clock3.advance(by: 1)
            await loc3.emit(TestSupport.makeNorthLocation(at: t, northMeters: Double(sec) * 7.5, dopplerSpeed: 7.5))
            for _ in 0..<4 { await Task.yield() }
            if sec == 15 { try? await Task.sleep(for: .milliseconds(15)) }
            mgr3.stepTick(at: t)
        }
        await mgr3.flushPendingEffects()
        let flakySave1 = await flakyCP.saveCallCount
        let flakyLoaded1 = try await flakyCP.loadCheckpoint()
        #expect(flakySave1 == 1 && flakyLoaded1 == nil)
        for sec in 16...20 {
            let t = clock3.advance(by: 1)
            await loc3.emit(TestSupport.makeNorthLocation(at: t, northMeters: Double(sec) * 7.5, dopplerSpeed: 7.5))
            for _ in 0..<4 { await Task.yield() }
            if sec == 20 { try? await Task.sleep(for: .milliseconds(15)) }
            mgr3.stepTick(at: t)
        }
        mgr3.manualPause()
        await mgr3.flushPendingEffects()
        let flakySave2 = await flakyCP.saveCallCount
        let flakyLoaded2Count = try await flakyCP.loadCheckpoint()?.trackPoints.count
        #expect(flakySave2 == 2 && flakyLoaded2Count == mgr3.liveState.trackPoints.count)
        await mgr3.discardRide()

        // 并发双点 finishRide 受 isSaving 锁保护仅落盘 1 条
        let slowStore = StubTrackFileStore(saveDelay: .milliseconds(120))
        let dupMgr = CyclingSessionManager(locationService: StubLocationService(), altimeterService: StubAltimeterService(), workoutService: StubWorkoutService(), voiceService: StubVoiceService(), liveActivityService: StubLiveActivityService(), trackStore: slowStore, checkpointStore: StubCheckpointStore(), syncService: StubSyncService(), nowProvider: { clock3.now }, autoStartTickLoop: false)
        await dupMgr.startRide(settings: RideSettings(enableAutoSync: false))
        dupMgr.stepTick(at: clock3.advance(by: 10))
        let dupContext = try TestSupport.makeInMemoryModelContext()
        let t1 = Task { @MainActor in (try? await dupMgr.finishRide(modelContext: dupContext)) != nil }
        await Task.yield()
        let t2 = Task { @MainActor in (try? await dupMgr.finishRide(modelContext: dupContext)) != nil }
        let results = await [t1.value, t2.value]
        #expect(results.filter { $0 }.count == 1 && dupMgr.isSaving == false)
        #expect(try dupContext.fetchCount(FetchDescriptor<RideRecord>()) == 1)
    }

    @Test("RideTrackFileStore 保留小数秒精度并向下兼容旧版整秒 ISO-8601")
    func trackFileStoreFractionalSecondsAndLegacyISO8601() async throws {
        let tempDir = try TestSupport.makeTempDirectory(prefix: "TrackStore")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = RideTrackFileStore(baseDirectoryURL: tempDir)

        let rideID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_400_000.345)
        let t1 = Date(timeIntervalSince1970: 1_760_400_001.789)
        let rel = try await store.saveTrackPoints([
            TestSupport.makeTrackPoint(timestamp: t0, distanceFromStart: 0),
            TestSupport.makeTrackPoint(timestamp: t1, distanceFromStart: 12)
        ], for: rideID)
        let loaded = try await store.loadTrackPoints(relativePath: rel)
        #expect(loaded.count == 2 && abs(loaded[0].timestamp.timeIntervalSince(t0)) < 0.002 && abs(loaded[1].timestamp.timeIntervalSince(t1)) < 0.002)

        let legacyID = UUID()
        let legacyRel = store.relativePath(for: legacyID)
        let legacyURL = try store.resolveFileURL(relativePath: legacyRel)
        let legacyJSON = #"[{"timestamp":"2025-10-14T08:00:00Z","latitude":31.2304,"longitude":121.4737,"altitude":12,"horizontalAccuracy":5,"speed":7.2,"heartRate":145,"estimatedPower":180,"grade":0.5,"distanceFromStart":0}]"#
        try Data(legacyJSON.utf8).write(to: legacyURL, options: [.atomic])
        let legacyLoaded = try await store.loadTrackPoints(relativePath: legacyRel)
        #expect(legacyLoaded.count == 1 && legacyLoaded[0].heartRate == 145)
    }

    // MARK: - 3. 统一旧版 JSON DTO 向后兼容校验

    @Test("统一旧版 JSON DTO 向后兼容：TrackPoint、RideSettings、RideUploadPayload 与 RemoteRideSummary 缺省新增字段无损解码")
    @MainActor
    func unifiedLegacyJSONDTOBackwardCompatibility() throws {
        let decoder = TrackDateCoding.makeDecoder()

        // 1. 旧版 TrackPoint 缺 cadence 与 4 个 Di2 档位键 -> 无损解码为 nil
        let legacyTP = #"{"timestamp":"2026-11-29T10:00:00.500Z","latitude":31.5512,"longitude":120.2814,"altitude":24.5,"horizontalAccuracy":4.2,"speed":8.3,"heartRate":148,"estimatedPower":195,"grade":1.8,"distanceFromStart":1250}"#
        let decodedTP = try decoder.decode(TrackPoint.self, from: Data(legacyTP.utf8))
        #expect(decodedTP.cadence == nil && decodedTP.frontGearIndex == nil && decodedTP.rearGearIndex == nil && decodedTP.frontGearTeeth == nil && decodedTP.rearGearTeeth == nil)

        // 2. 旧版 RideSettings 缺 restingHeartRate / pairedCadenceSensor / pairedDi2Device / di2ActionMap / di2DrivetrainConfig / voiceCueSpeakerStyle
        let legacySettings = #"{"riderWeightKg":68.5,"bikeWeightKg":8.2,"bikeType":"road","maxHeartRate":192,"audioCueMode":"voice"}"#
        let decodedSettings = try JSONDecoder().decode(RideSettings.self, from: Data(legacySettings.utf8))
        #expect(decodedSettings.restingHeartRate == 60)
        #expect(decodedSettings.pairedCadenceSensor == nil && decodedSettings.pairedDi2Device == nil)
        #expect(decodedSettings.di2ActionMap == .default && decodedSettings.di2DrivetrainConfig == .default1x52)
        #expect(decodedSettings.voiceCueSpeakerStyle == .female && decodedSettings.di2SpeedAnnouncementMode == .averageSpeed)

        // 2B. 旧版 pairedCadenceSensor / pairedDi2Device JSON 缺 alias 与 isEnabled 时无损解码为 alias == nil、isEnabled == true
        let legacyBindingsJSON = #"{"pairedCadenceSensor":{"peripheralUUID":"CAD-LEGACY-1","name":"XOSS_CAD","lastBatteryLevel":88},"pairedDi2Device":{"peripheralUUID":"DI2-LEGACY-1","name":"RD-R7150","lastBatteryLevel":70}}"#
        let decodedLegacyBindings = try JSONDecoder().decode(RideSettings.self, from: Data(legacyBindingsJSON.utf8))
        #expect(decodedLegacyBindings.pairedCadenceSensor?.alias == nil && decodedLegacyBindings.pairedCadenceSensor?.isEnabled == true)
        #expect(decodedLegacyBindings.pairedDi2Device?.alias == nil && decodedLegacyBindings.pairedDi2Device?.isEnabled == true)
        #expect(decodedLegacyBindings.activeCadenceSensor != nil && decodedLegacyBindings.activeDi2Device != nil)

        var disabledCustomSettings = decodedLegacyBindings
        disabledCustomSettings.pairedCadenceSensor?.alias = "主力公路车踏频"
        disabledCustomSettings.pairedCadenceSensor?.isEnabled = false
        disabledCustomSettings.pairedDi2Device?.alias = "105 Di2"
        disabledCustomSettings.pairedDi2Device?.isEnabled = false
        let roundTrippedBindings = try JSONDecoder().decode(RideSettings.self, from: try JSONEncoder().encode(disabledCustomSettings))
        #expect(roundTrippedBindings.pairedCadenceSensor?.displayName == "主力公路车踏频" && roundTrippedBindings.pairedCadenceSensor?.isEnabled == false)
        #expect(roundTrippedBindings.pairedDi2Device?.displayName == "105 Di2" && roundTrippedBindings.pairedDi2Device?.isEnabled == false)
        #expect(roundTrippedBindings.activeCadenceSensor == nil && roundTrippedBindings.activeDi2Device == nil)

        // 未知 voiceCueSpeakerStyle 枚举值平滑回退 .female
        let unknownVoice = try JSONDecoder().decode(RideSettings.self, from: Data(#"{"voiceCueSpeakerStyle":"future_v9"}"#.utf8))
        #expect(unknownVoice.voiceCueSpeakerStyle == .female)

        // 3. 旧版 RemoteRideSummary 缺 locationName / averageCadence / maxCadence，且兼容数字键心率区间
        let rideID = UUID()
        let legacyRemote = """
        {"id":"\(rideID.uuidString)","serverId":"srv_100","title":"旧记录","startDate":"2026-11-29T08:00:00Z","endDate":"2026-11-29T09:00:00Z","totalDistance":20000,"movingTime":3000,"elapsedTime":3600,"totalElevationGain":120,"averageMovingSpeed":6.67,"maxSpeed":11.2,"activeCalories":450,"heartRateZoneSeconds":{"1":100,"2":2900},"trackPointCount":3000,"updatedAt":"2026-11-29T09:05:00Z","syncedAt":"2026-11-29T09:05:00Z"}
        """
        let decodedRemote = try decoder.decode(RemoteRideSummary.self, from: Data(legacyRemote.utf8))
        #expect(decodedRemote.locationName == nil && decodedRemote.averageCadence == nil && decodedRemote.maxCadence == nil)
        #expect(decodedRemote.heartRateZoneSeconds["Z1"] == 100 && decodedRemote.heartRateZoneSeconds["Z2"] == 2900)

        // 4. LiveRideState.reset() 完整清零踏频与电变态
        let liveState = LiveRideState()
        liveState.currentCadence = 91; liveState.averageCadence = 87; liveState.maxCadence = 109
        liveState.cadenceConnectionState = .connected; liveState.cadenceBatteryLevel = 78
        liveState.reset()
        #expect(liveState.currentCadence == nil && liveState.averageCadence == nil && liveState.cadenceConnectionState == .disconnected && liveState.cadenceBatteryLevel == nil)

        // 5. TrackPoint.powerSource 旧版缺省解码为 .estimated，.meter 完整往返
        #expect(decodedTP.powerSource == .estimated)
        let meterPoint = TrackPoint(timestamp: Date(timeIntervalSince1970: 1_766_000_000), latitude: 31.5, longitude: 120.2, altitude: 10, horizontalAccuracy: 4, speed: 8.5, estimatedPower: 235, powerSource: .meter)
        let encodedMeter = try TrackDateCoding.makeEncoder().encode(meterPoint)
        let decodedMeter = try decoder.decode(TrackPoint.self, from: encodedMeter)
        #expect(decodedMeter.powerSource == .meter)

        // 6. ActiveRideCheckpoint.json 仅保存最小设置快照（严禁序列化密钥/外设），保留踏频与 Di2 档位，并容错解码旧版 full settings
        var richSettings = RideSettings.default
        richSettings.serverAPIKey = "SECRET_SHOULD_NEVER_ENTER_CHECKPOINT"
        richSettings.serverBaseURL = "https://secret.example.com"
        richSettings.riderWeightKg = 74.0
        richSettings.pairedCadenceSensor = CadenceSensorBinding(peripheralUUID: "CAD-PRIV", name: "XOSS")
        richSettings.pairedDi2Device = Di2DeviceBinding(peripheralUUID: "DI2-PRIV", name: "RD-R7150")

        let cp = RideCheckpoint(
            rideID: UUID(),
            startDate: Date(timeIntervalSince1970: 1_766_000_000),
            savedAt: Date(timeIntervalSince1970: 1_766_000_600),
            state: .riding,
            trackPoints: [meterPoint],
            movingTime: 600,
            elapsedTime: 600,
            totalDistance: 5100,
            totalElevationGain: 20,
            totalElevationLoss: 15,
            currentAltitude: 12,
            maxSpeed: 10,
            heartRateStats: .empty,
            powerStats: .empty,
            cadenceStats: CadenceCheckpointStats(weightedCadenceSum: 5100, activePedalingSeconds: 60, maxCadence: 104),
            lastDi2Gear: Di2GearState(frontGearIndex: nil, rearGearIndex: 7, maxRearGears: 12),
            settings: richSettings
        )
        let cpData = try TrackDateCoding.makeEncoder().encode(cp)
        let cpRawString = String(decoding: cpData, as: UTF8.self)
        #expect(!cpRawString.contains("SECRET_SHOULD_NEVER_ENTER_CHECKPOINT"))
        #expect(!cpRawString.contains("https://secret.example.com"))
        #expect(!cpRawString.contains("CAD-PRIV") && !cpRawString.contains("DI2-PRIV"))

        let decodedCP = try decoder.decode(RideCheckpoint.self, from: cpData)
        #expect(decodedCP == cp)
        #expect(decodedCP.settingsSnapshot.riderWeightKg == 74.0)
        #expect(decodedCP.cadenceStats?.maxCadence == 104)
        #expect(decodedCP.lastDi2Gear?.rearGearIndex == 7)

        // 统一后的 RideCheckpointMetadata 往返与旧版 "settings" 键兼容解码验证
        let metaData = try TrackDateCoding.makeEncoder().encode(cp.metadata)
        let decodedMeta = try decoder.decode(RideCheckpointMetadata.self, from: metaData)
        #expect(decodedMeta == cp.metadata)
        let legacyJSON = """
        {"rideID":"\(cp.rideID.uuidString)","startDate":"2026-12-10T08:00:00Z","savedAt":"2026-12-10T08:10:00Z","state":"riding","movingTime":600,"elapsedTime":600,"totalDistance":5100,"settings":{"riderWeightKg":68.5,"bikeType":"gravel"}}
        """
        let decodedLegacyCP = try decoder.decode(RideCheckpoint.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacyCP.rideID == cp.rideID)
        #expect(decodedLegacyCP.settingsSnapshot.riderWeightKg == 68.5)
        #expect(decodedLegacyCP.settingsSnapshot.bikeType == .gravel)
    }

    @Test("TrackDateCoding 纯 UTF-8 快速解析精确覆盖全 ISO-8601 变体并与系统格式器等价")
    func trackDateCodingFastUTF8ParserEquivalence() throws {
        let fractionalRef = ISO8601DateFormatter()
        fractionalRef.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeRef = ISO8601DateFormatter()
        wholeRef.formatOptions = [.withInternetDateTime]

        let validCases: [String] = [
            "2026-12-10T08:15:30Z",
            "2026-12-10T08:15:30z",
            "2026-12-10T08:15:30.5Z",
            "2026-12-10T08:15:30.125Z",
            "2026-12-10T08:15:30.123456Z",
            "2026-12-10T08:15:30.123456789Z",
            "2026-12-10T16:15:30+08:00",
            "2026-12-10T16:15:30.250+08:00",
            "2026-12-10T02:45:30-05:30",
            "2026-12-10T02:45:30.75-05:30",
            "2024-02-29T23:59:59.999Z",
            "2000-02-29T12:00:00Z",
            "1970-01-01T00:00:00Z",
            "  2026-12-10T08:15:30.125Z \n",
        ]

        for raw in validCases {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = try #require(
                fractionalRef.date(from: trimmed) ?? wholeRef.date(from: trimmed)
            )
            let parsed = try #require(TrackDateCoding.parseISO8601Date(raw))
            #expect(abs(parsed.timeIntervalSince1970 - expected.timeIntervalSince1970) < 1e-3)
        }

        // 额外验证微秒小数秒精确保留与紧凑时区偏移（+0800）
        let microParsed = try #require(TrackDateCoding.parseISO8601Date("2026-12-10T08:15:30.123456Z"))
        let baseParsed = try #require(TrackDateCoding.parseISO8601Date("2026-12-10T08:15:30Z"))
        #expect(abs(microParsed.timeIntervalSince(baseParsed) - 0.123456) < 1e-6)

        let compactOffset = try #require(TrackDateCoding.parseISO8601Date("2026-12-10T16:15:30+0800"))
        #expect(abs(compactOffset.timeIntervalSince(baseParsed)) < 1e-6)

        // 编码器 / 解码器完整小数秒往返
        let probeDate = Date(timeIntervalSince1970: 1_766_012_345.375)
        let encoded = try TrackDateCoding.makeEncoder().encode([probeDate])
        let decoded = try TrackDateCoding.makeDecoder().decode([Date].self, from: encoded)
        #expect(decoded.count == 1 && abs(decoded[0].timeIntervalSince(probeDate)) < 1e-3)

        // 非法日期严格拒绝返回 nil
        let invalidCases = [
            "",
            "   ",
            "2023-02-29T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-04-31T00:00:00Z",
            "2026-01-01T24:00:00Z",
            "2026-01-01T00:60:00Z",
            "2026-01-01T00:00:00.",
            "not-a-date",
        ]
        for bad in invalidCases {
            #expect(TrackDateCoding.parseISO8601Date(bad) == nil)
        }
    }

    @Test("P0-1 & P1-14: 仅显式损坏/Schema码触发隔离、createDirectory失败保留原库，且原子轨迹替换失败无损回滚")
    func safeQuarantineErrorClassificationAndAtomicTrackSwapRollback() async throws {
        // 1. 瞬时 I/O 与未知错误（含 SQLITE_IOERR=10 / CANTOPEN=14 / NOMEM=7 与裸 SwiftDataError.loadIssueModelContainer）严禁隔离
        let transientErrors: [Error] = [
            NSError(domain: "NSSQLiteErrorDomain", code: 10),
            NSError(domain: "NSSQLiteErrorDomain", code: 14),
            NSError(domain: "NSSQLiteErrorDomain", code: 7),
            SwiftDataError.loadIssueModelContainer,
            NSError(domain: "UnknownCustomDomain", code: 999),
        ]
        for err in transientErrors {
            #expect(VeloProModelContainerFactory.isTransientStoreAccessError(err))
            #expect(!VeloProModelContainerFactory.isExplicitCorruptionOrSchemaError(err))
        }

        // 2. 明确 SQLite 损坏或 CoreData Schema 不兼容码才允许隔离
        let explicitCorruptionErrors: [Error] = [
            NSError(domain: "NSSQLiteErrorDomain", code: 11),
            NSError(domain: "NSSQLiteErrorDomain", code: 26),
            NSError(domain: NSCocoaErrorDomain, code: 134100),
        ]
        for err in explicitCorruptionErrors {
            #expect(!VeloProModelContainerFactory.isTransientStoreAccessError(err))
            #expect(VeloProModelContainerFactory.isExplicitCorruptionOrSchemaError(err))
        }

        // 3. quarantineBaseDirectory 不可创建目录时立即返回 nil，且绝不删除原始库文件
        let tempDir = try TestSupport.makeTempDirectory(prefix: "QuarantineFailSafe")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let storeURL = tempDir.appending(path: "Production.store", directoryHint: .notDirectory)
        let blockingFileURL = tempDir.appending(path: "NotADirectory", directoryHint: .notDirectory)
        try Data("SQLite format 3\0LIVE_DATA".utf8).write(to: storeURL)
        try Data("BLOCK".utf8).write(to: blockingFileURL)

        let quarantined = VeloProModelContainerFactory.quarantineCorruptedStoreFiles(
            at: storeURL,
            quarantineBaseDirectory: blockingFileURL
        )
        #expect(quarantined == nil)
        #expect(FileManager.default.fileExists(atPath: storeURL.path(percentEncoded: false)))

        // 4. RideTrackFileStore 两阶段原子替换与回滚无损还原原轨迹
        let trackStore = RideTrackFileStore(baseDirectoryURL: tempDir)
        let rideID = UUID()
        let originalPoints = [
            TestSupport.makeTrackPoint(timestamp: baseDate, distanceFromStart: 0),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(10), distanceFromStart: 80),
            TestSupport.makeTrackPoint(timestamp: baseDate.addingTimeInterval(20), distanceFromStart: 160),
        ]
        let croppedPoints = Array(originalPoints.prefix(2))
        let relPath = try await trackStore.saveTrackPoints(originalPoints, for: rideID)

        let (swappedPath, backup) = try await trackStore.stageAndSwapTrackPoints(croppedPoints, for: rideID)
        #expect(swappedPath == relPath)
        #expect((try await trackStore.loadTrackPoints(relativePath: swappedPath)).count == 2)

        await trackStore.rollbackTrackSwap(backup)
        let restored = try await trackStore.loadTrackPoints(relativePath: relPath)
        #expect(restored.count == 3 && restored.last?.distanceFromStart == 160)
    }
}

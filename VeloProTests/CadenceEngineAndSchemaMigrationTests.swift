//
//  CadenceEngineAndSchemaMigrationTests.swift
//  VeloProTests
//

import Foundation
import SwiftData
import Testing
@testable import VeloPro

@Suite("踏频引擎、模型向后兼容与 SwiftData V1->V2 磁盘迁移测试", .serialized)
struct CadenceEngineAndSchemaMigrationTests {
    private let baseDate = Date(timeIntervalSince1970: 1_796_000_000)

    // MARK: - Helpers

    private func makeTemporaryStoreDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProMigrationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCrankOnlyPacket(revs: UInt16, eventTime: UInt16) -> Data {
        Data([
            BLECSCCadenceParser.crankRevolutionDataPresentMask,
            UInt8(revs & 0xFF),
            UInt8(revs >> 8),
            UInt8(eventTime & 0xFF),
            UInt8(eventTime >> 8),
        ])
    }

    private func makeWheelAndCrankPacket(
        wheelRevs: UInt32,
        wheelEventTime: UInt16,
        crankRevs: UInt16,
        crankEventTime: UInt16
    ) -> Data {
        Data([
            BLECSCCadenceParser.wheelRevolutionDataPresentMask | BLECSCCadenceParser.crankRevolutionDataPresentMask,
            UInt8(wheelRevs & 0xFF),
            UInt8((wheelRevs >> 8) & 0xFF),
            UInt8((wheelRevs >> 16) & 0xFF),
            UInt8((wheelRevs >> 24) & 0xFF),
            UInt8(wheelEventTime & 0xFF),
            UInt8(wheelEventTime >> 8),
            UInt8(crankRevs & 0xFF),
            UInt8(crankRevs >> 8),
            UInt8(crankEventTime & 0xFF),
            UInt8(crankEventTime >> 8),
        ])
    }

    private func makeSpeedOnlyPacket(wheelRevs: UInt32, wheelEventTime: UInt16) -> Data {
        Data([
            BLECSCCadenceParser.wheelRevolutionDataPresentMask,
            UInt8(wheelRevs & 0xFF),
            UInt8((wheelRevs >> 8) & 0xFF),
            UInt8((wheelRevs >> 16) & 0xFF),
            UInt8((wheelRevs >> 24) & 0xFF),
            UInt8(wheelEventTime & 0xFF),
            UInt8(wheelEventTime >> 8),
        ])
    }

    // MARK: - 1. 真实磁盘 SwiftData V1 -> V2 迁移测试

    @Test("真实磁盘 SwiftData V1 建库写入后经 VeloProMigrationPlan 无损迁移至 V2 并支持新踏频字段持久化")
    @MainActor
    func realDiskMigrationFromSchemaV1ToV2PreservesAllFieldsAndPersistsCadence() throws {
        let tempDir = try makeTemporaryStoreDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let storeURL = tempDir.appending(path: "velopro_v1_to_v2.store")

        let rideID = UUID()
        let hkUUID = UUID()
        let start = baseDate
        let end = baseDate.addingTimeInterval(3_600)
        let updated = baseDate.addingTimeInterval(3_650)
        let synced = baseDate.addingTimeInterval(3_660)
        let zones: [String: TimeInterval] = [
            "Z1": 300,
            "Z2": 1_200,
            "Z3": 1_100,
            "Z4": 600,
            "Z5": 100,
        ]

        // 阶段 1：以 V1 Schema 在真实磁盘建库并写入一条完整历史骑行记录后关闭容器
        do {
            let v1Schema = Schema(versionedSchema: VeloProSchemaV1.self)
            let v1Config = ModelConfiguration(schema: v1Schema, url: storeURL)
            let v1Container = try ModelContainer(for: v1Schema, configurations: [v1Config])
            let v1Context = ModelContext(v1Container)

            let legacyRecord = VeloProSchemaV1.RideRecord(
                id: rideID,
                title: "太湖环线历史记录",
                startDate: start,
                endDate: end,
                totalDistance: 42_150.5,
                movingTime: 3_300,
                elapsedTime: 3_600,
                totalElevationGain: 285.4,
                totalElevationLoss: 281.2,
                averageMovingSpeed: 12.77,
                maxSpeed: 16.4,
                averageHeartRate: 152,
                maxHeartRate: 178,
                averagePower: 196.5,
                maxPower: 412.0,
                normalizedPowerWatts: 208.3,
                activeCalories: 742.5,
                heartRateZoneSeconds: zones,
                trackFileRelativePath: "VeloPro/Tracks/\(rideID.uuidString).json",
                trackPointCount: 3_300,
                healthKitWorkoutUUID: hkUUID,
                importAlgorithmVersion: 3,
                syncStatus: .synced,
                serverId: "srv_legacy_001",
                updatedAt: updated,
                syncedAt: synced,
                locationName: "滨湖区, 中国"
            )
            v1Context.insert(legacyRecord)
            try v1Context.save()
        }

        // 阶段 2：以 V2 Schema + VeloProMigrationPlan 打开同一磁盘 SQLite 文件并校验无损迁移
        do {
            let v2Schema = Schema(versionedSchema: VeloProSchemaV2.self)
            let v2Config = ModelConfiguration(schema: v2Schema, url: storeURL)
            let v2Container = try ModelContainer(
                for: v2Schema,
                migrationPlan: VeloProMigrationPlan.self,
                configurations: [v2Config]
            )
            let v2Context = ModelContext(v2Container)

            let records = try v2Context.fetch(FetchDescriptor<RideRecord>())
            #expect(records.count == 1)

            let migrated = try #require(records.first)
            #expect(migrated.id == rideID)
            #expect(migrated.title == "太湖环线历史记录")
            #expect(migrated.locationName == "滨湖区, 中国")
            #expect(migrated.startDate == start)
            #expect(migrated.endDate == end)
            #expect(migrated.totalDistance == 42_150.5)
            #expect(migrated.movingTime == 3_300)
            #expect(migrated.elapsedTime == 3_600)
            #expect(migrated.totalElevationGain == 285.4)
            #expect(migrated.totalElevationLoss == 281.2)
            #expect(migrated.averageMovingSpeed == 12.77)
            #expect(migrated.maxSpeed == 16.4)
            #expect(migrated.averageHeartRate == 152)
            #expect(migrated.maxHeartRate == 178)
            #expect(migrated.averagePower == 196.5)
            #expect(migrated.maxPower == 412.0)
            #expect(migrated.normalizedPowerWatts == 208.3)
            #expect(migrated.activeCalories == 742.5)
            #expect(migrated.heartRateZoneSeconds["Z2"] == 1_200)
            #expect(migrated.heartRateZoneSeconds["Z4"] == 600)
            #expect(migrated.trackFileRelativePath == "VeloPro/Tracks/\(rideID.uuidString).json")
            #expect(migrated.trackPointCount == 3_300)
            #expect(migrated.healthKitWorkoutUUID == hkUUID)
            #expect(migrated.importAlgorithmVersion == 3)
            #expect(migrated.syncStatus == .synced)
            #expect(migrated.serverId == "srv_legacy_001")
            #expect(migrated.updatedAt == updated)
            #expect(migrated.syncedAt == synced)

            // V2 新增踏频字段默认 nil
            #expect(migrated.averageCadence == nil)
            #expect(migrated.maxCadence == nil)

            // 写入新踏频字段并落盘
            migrated.averageCadence = 88
            migrated.maxCadence = 116
            try v2Context.save()
        }

        // 阶段 3：重新打开 V2 磁盘库确认新写入踏频字段持久生效
        do {
            let v2Schema = Schema(versionedSchema: VeloProSchemaV2.self)
            let v2Config = ModelConfiguration(schema: v2Schema, url: storeURL)
            let v2Container = try ModelContainer(
                for: v2Schema,
                migrationPlan: VeloProMigrationPlan.self,
                configurations: [v2Config]
            )
            let v2Context = ModelContext(v2Container)
            let records = try v2Context.fetch(FetchDescriptor<RideRecord>())
            let reloaded = try #require(records.first)
            #expect(reloaded.averageCadence == 88)
            #expect(reloaded.maxCadence == 116)
            #expect(reloaded.makeUploadPayload(trackPoints: []).averageCadence == 88)
            #expect(reloaded.makeUploadPayload(trackPoints: []).maxCadence == 116)
        }
    }

    @Test("模拟真机既有未版本化 V1 磁盘库平滑升级至 VeloProSchemaV2 + VeloProMigrationPlan")
    @MainActor
    func unversionedLegacyDiskStoreUpgradesCleanlyToV2() throws {
        let tempDir = try makeTemporaryStoreDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let storeURL = tempDir.appending(path: "velopro_unversioned_legacy.store")
        let rideID = UUID()

        // 模拟真机旧版 App：使用未版本化的 Schema([RideRecord.self]) 建库
        do {
            let legacySchema = Schema([VeloProSchemaV1.RideRecord.self])
            let legacyConfig = ModelConfiguration(schema: legacySchema, url: storeURL)
            let legacyContainer = try ModelContainer(for: legacySchema, configurations: [legacyConfig])
            let context = ModelContext(legacyContainer)

            context.insert(
                VeloProSchemaV1.RideRecord(
                    id: rideID,
                    title: "旧版真机存量记录",
                    startDate: baseDate,
                    endDate: baseDate.addingTimeInterval(1_800),
                    totalDistance: 15_000,
                    movingTime: 1_700,
                    elapsedTime: 1_800,
                    totalElevationGain: 90,
                    averageMovingSpeed: 8.82,
                    maxSpeed: 12.1,
                    trackFileRelativePath: "VeloPro/Tracks/\(rideID.uuidString).json",
                    trackPointCount: 1_700,
                    locationName: "无锡市, 中国"
                )
            )
            try context.save()
        }

        // 用 V2 Schema + MigrationPlan 打开同一真机库文件
        let v2Schema = Schema(versionedSchema: VeloProSchemaV2.self)
        let v2Config = ModelConfiguration(schema: v2Schema, url: storeURL)
        let v2Container = try ModelContainer(
            for: v2Schema,
            migrationPlan: VeloProMigrationPlan.self,
            configurations: [v2Config]
        )
        let v2Context = ModelContext(v2Container)
        let fetched = try v2Context.fetch(FetchDescriptor<RideRecord>())
        #expect(fetched.count == 1)
        let record = try #require(fetched.first)
        #expect(record.id == rideID)
        #expect(record.title == "旧版真机存量记录")
        #expect(record.locationName == "无锡市, 中国")
        #expect(record.averageCadence == nil)
        #expect(record.maxCadence == nil)
    }

    // MARK: - 2. 旧版 JSON 向后兼容与实时状态契约测试

    @Test("旧版 TrackPoint JSON 缺省 cadence 字段无损解码为 nil 且新版支持编解码")
    func trackPointLegacyJSONDecodingAndRoundTrip() throws {
        let legacyJSON = """
        {
          "timestamp": "2026-11-29T10:00:00.500Z",
          "latitude": 31.5512,
          "longitude": 120.2814,
          "altitude": 24.5,
          "horizontalAccuracy": 4.2,
          "speed": 8.3,
          "heartRate": 148,
          "estimatedPower": 195.0,
          "grade": 1.8,
          "distanceFromStart": 1250.0
        }
        """

        let decoder = TrackDateCoding.makeDecoder()
        let legacyPoint = try decoder.decode(TrackPoint.self, from: Data(legacyJSON.utf8))
        #expect(legacyPoint.cadence == nil)
        #expect(legacyPoint.heartRate == 148)
        #expect(legacyPoint.distanceFromStart == 1250.0)

        let modernPoint = TrackPoint(
            timestamp: baseDate,
            latitude: 31.5512,
            longitude: 120.2814,
            altitude: 25.0,
            horizontalAccuracy: 3.5,
            speed: 8.6,
            heartRate: 150,
            estimatedPower: 205.0,
            grade: 2.1,
            distanceFromStart: 1300.0,
            cadence: 92
        )
        let encoder = TrackDateCoding.makeEncoder()
        let encoded = try encoder.encode(modernPoint)
        let decoded = try decoder.decode(TrackPoint.self, from: encoded)
        #expect(decoded.cadence == 92)
        #expect(decoded == modernPoint)
    }

    @Test("旧版 RideSettings JSON 缺省 pairedCadenceSensor 无损解码为 nil 且新版绑定信息可持久化")
    func rideSettingsLegacyJSONDecodingAndCadenceBindingRoundTrip() throws {
        let legacySettingsJSON = """
        {
          "riderWeightKg": 68.0,
          "hasCustomRiderWeight": true,
          "bikeWeightKg": 8.5,
          "bikeType": "road",
          "rollingResistanceCoefficient": 0.006,
          "dragAreaCdA": 0.42,
          "maxHeartRate": 192,
          "restingHeartRate": 58,
          "isMaxHeartRateLockedManually": false,
          "isRestingHeartRateLockedManually": false,
          "isScreenLockEnabled": false,
          "isAutoPauseEnabled": true,
          "autoPauseSpeedThresholdKmh": 3.0,
          "autoResumeSpeedThresholdKmh": 5.0,
          "autoPauseDelaySeconds": 3.0,
          "autoResumeDistanceMeters": 12.0,
          "audioCueMode": "soundEffect",
          "serverBaseURL": "http://YOUR_SERVER_IP:8765",
          "serverAPIKey": "sample-key",
          "enableAutoSync": true,
          "physicsCalibrationVersion": 2
        }
        """

        let legacyDecoded = try JSONDecoder().decode(RideSettings.self, from: Data(legacySettingsJSON.utf8))
        #expect(legacyDecoded.pairedCadenceSensor == nil)
        #expect(legacyDecoded.riderWeightKg == 68.0)

        let binding = CadenceSensorBinding(
            peripheralUUID: "5A9D3F10-4D2C-4E8B-9F7A-123456789ABC",
            name: "XOSS ARENA C5368",
            lastBatteryLevel: 85,
            lastBatteryUpdatedAt: baseDate
        )
        var modernSettings = RideSettings.default
        modernSettings.pairedCadenceSensor = binding

        let encoded = try JSONEncoder().encode(modernSettings)
        let decoded = try JSONDecoder().decode(RideSettings.self, from: encoded)
        #expect(decoded.pairedCadenceSensor == binding)
        #expect(decoded.pairedCadenceSensor?.lastBatteryLevel == 85)
    }

    @Test("RideUploadPayload、RemoteRideSummary 兼容缺省踏频字段的旧 JSON 且 LiveRideState.reset 完整清零踏频态")
    @MainActor
    func cloudDTOsBackwardCompatibilityAndLiveStateReset() throws {
        let rideID = UUID()
        let legacyRemoteJSON = """
        {
          "id": "\(rideID.uuidString)",
          "serverId": "srv_100",
          "title": "旧版云端记录",
          "startDate": "2026-11-29T08:00:00Z",
          "endDate": "2026-11-29T09:00:00Z",
          "totalDistance": 20000,
          "movingTime": 3000,
          "elapsedTime": 3600,
          "totalElevationGain": 120,
          "totalElevationLoss": 115,
          "averageMovingSpeed": 6.67,
          "maxSpeed": 11.2,
          "activeCalories": 450,
          "heartRateZoneSeconds": {"Z1": 100, "Z2": 2900, "Z3": 0, "Z4": 0, "Z5": 0},
          "trackPointCount": 3000,
          "updatedAt": "2026-11-29T09:05:00Z",
          "syncedAt": "2026-11-29T09:05:00Z"
        }
        """
        let decoder = TrackDateCoding.makeDecoder()
        let legacyRemote = try decoder.decode(RemoteRideSummary.self, from: Data(legacyRemoteJSON.utf8))
        #expect(legacyRemote.averageCadence == nil)
        #expect(legacyRemote.maxCadence == nil)

        let modernPayload = RideUploadPayload(
            id: rideID,
            title: "带踏频骑行",
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(1800),
            totalDistance: 12000,
            movingTime: 1700,
            elapsedTime: 1800,
            totalElevationGain: 60,
            totalElevationLoss: 58,
            averageMovingSpeed: 7.06,
            maxSpeed: 10.5,
            averageHeartRate: 145,
            maxHeartRate: 168,
            averagePower: 175,
            maxPower: 340,
            activeCalories: 310,
            heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
            updatedAt: baseDate.addingTimeInterval(1810),
            trackPoints: [],
            averageCadence: 89,
            maxCadence: 112
        )
        let encodedPayload = try TrackDateCoding.makeEncoder().encode(modernPayload)
        let decodedPayload = try decoder.decode(RideUploadPayload.self, from: encodedPayload)
        #expect(decodedPayload.averageCadence == 89)
        #expect(decodedPayload.maxCadence == 112)

        let liveState = LiveRideState()
        liveState.currentCadence = 91
        liveState.averageCadence = 87
        liveState.maxCadence = 109
        liveState.cadenceConnectionState = .connected
        liveState.cadenceBatteryLevel = 78
        liveState.reset()

        #expect(liveState.currentCadence == nil)
        #expect(liveState.averageCadence == nil)
        #expect(liveState.maxCadence == nil)
        #expect(liveState.cadenceConnectionState == .disconnected)
        #expect(liveState.cadenceBatteryLevel == nil)
    }

    // MARK: - 3. BLECSCCadenceParser 0x2A5B 全覆盖测试

    @Test("BLECSCCadenceParser 精确解析仅踏频包、轮速+踏频混合包及非零起始下标 Data 切片")
    func parserDecodesCrankOnlyAndCombinedPackets() {
        let crankOnly = makeCrankOnlyPacket(revs: 0x1234, eventTime: 0xABCD)
        #expect(
            BLECSCCadenceParser.parse(crankOnly)
                == .crank(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 0x1234, lastCrankEventTime: 0xABCD))
        )

        let combined = makeWheelAndCrankPacket(
            wheelRevs: 0x0012_3456,
            wheelEventTime: 0x2211,
            crankRevs: 0x4567,
            crankEventTime: 0x89AB
        )
        #expect(
            BLECSCCadenceParser.parse(combined)
                == .crank(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 0x4567, lastCrankEventTime: 0x89AB))
        )

        // 验证非零 startIndex 的 Data 子切片同样安全解析不越界
        var prefixed = Data([0xFF, 0xEE])
        prefixed.append(crankOnly)
        let subslice = prefixed[2..<prefixed.count]
        #expect(
            BLECSCCadenceParser.parse(subslice)
                == .crank(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 0x1234, lastCrankEventTime: 0xABCD))
        )
    }

    @Test("BLECSCCadenceParser 识别纯速度模式报文并安全拦截各类截断畸形报文")
    func parserDetectsSpeedOnlyModeAndMalformedPackets() {
        let speedOnly = makeSpeedOnlyPacket(wheelRevs: 12_345, wheelEventTime: 4_096)
        #expect(BLECSCCadenceParser.parse(speedOnly) == .speedModeOnly)

        // 空报文
        #expect(BLECSCCadenceParser.parse(Data()) == .malformed)
        // 标志位全 0
        #expect(BLECSCCadenceParser.parse(Data([0x00, 0x01, 0x02, 0x03, 0x04])) == .malformed)
        // 仅踏频标志但长度不足（4 字节 < 5 字节）
        #expect(BLECSCCadenceParser.parse(Data([0x02, 0x01, 0x00, 0x02])) == .malformed)
        // 轮速+踏频标志但长度不足（10 字节 < 11 字节）
        #expect(BLECSCCadenceParser.parse(Data([0x03, 1, 2, 3, 4, 5, 6, 7, 8, 9])) == .malformed)
        // 纯速度标志但截断（3 字节 < 7 字节）
        #expect(BLECSCCadenceParser.parse(Data([0x01, 0x10, 0x20])) == .malformed)
    }

    // MARK: - 4. CadenceMetricsProcessor 核心算法全覆盖测试

    @Test("首包仅锚定不跳变，随后精确计算 85–95 RPM 区间踩踏读数")
    func processorAnchorsOnFirstPacketAndComputesAccurateRPM() {
        var processor = CadenceMetricsProcessor()

        // 首包仅建立锚点
        let first = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 100, lastCrankEventTime: 10_000),
            at: baseDate
        )
        #expect(first.currentCadence == nil)
        #expect(first.averageCadence == nil)
        #expect(first.maxCadence == nil)

        // 85 RPM：3 revs / (3 * 60 / 85 = 2.11765s -> 2168 ticks) => 85.02 RPM -> 85
        let s1 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 103, lastCrankEventTime: 12_168),
            at: baseDate.addingTimeInterval(2.12)
        )
        #expect(s1.currentCadence == 85)
        #expect(s1.averageCadence == 85)
        #expect(s1.maxCadence == 85)

        // 90 RPM：3 revs / 2.0s (2048 ticks) => 90.0 RPM
        let s2 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 106, lastCrankEventTime: 14_216),
            at: baseDate.addingTimeInterval(4.12)
        )
        #expect(s2.currentCadence == 90)
        #expect(s2.maxCadence == 90)

        // 95 RPM：3 revs / (3 * 60 / 95 = 1.89474s -> 1940 ticks) => 95.01 RPM -> 95
        let s3 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 109, lastCrankEventTime: 16_156),
            at: baseDate.addingTimeInterval(6.02)
        )
        #expect(s3.currentCadence == 95)
        #expect(s3.maxCadence == 95)
        // 总转数 9 圈 / 总有效时间 ((2168 + 2048 + 1940)/1024 = 6.0117s) * 60 = 89.82 -> 90 RPM
        #expect(s3.averageCadence == 90)
    }

    @Test("16-bit 曲柄转数与事件时间戳 65535 -> 0 双重回绕安全计算无溢出")
    func processorHandlesUInt16WrapAroundForRevolutionsAndEventTime() {
        var processor = CadenceMetricsProcessor()

        // 接近 UInt16.max 处建立锚点
        processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 65_534, lastCrankEventTime: 65_000),
            at: baseDate
        )

        // 曲柄转数回绕：65534 -> 1 (delta = 3 revs)
        // 时间戳回绕：65000 -> 1512 (delta = 2048 ticks = 2.0s)
        // 预期踏频：3 / 2.0 * 60 = 90 RPM
        let wrapped = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 1, lastCrankEventTime: 1_512),
            at: baseDate.addingTimeInterval(2.0)
        )
        #expect(wrapped.currentCadence == 90)
        #expect(wrapped.averageCadence == 90)
        #expect(wrapped.maxCadence == 90)
    }

    @Test("拦截零时间差毛刺与超过 220 RPM 非生理毛刺且不污染后续正常读数")
    func processorFiltersZeroDeltaTimeAndOver220RPMGlitches() {
        var processor = CadenceMetricsProcessor()

        processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 10, lastCrankEventTime: 1_000),
            at: baseDate
        )
        // 正常 90 RPM (3 revs / 2048 ticks)
        let normal = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 13, lastCrankEventTime: 3_048),
            at: baseDate.addingTimeInterval(2.0)
        )
        #expect(normal.currentCadence == 90)
        #expect(normal.maxCadence == 90)

        // 零时间差毛刺：deltaRevs = 2, deltaTimeTicks = 0
        let zeroTimeGlitch = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 15, lastCrankEventTime: 3_048),
            at: baseDate.addingTimeInterval(2.5)
        )
        #expect(zeroTimeGlitch.currentCadence == 90)
        #expect(zeroTimeGlitch.averageCadence == 90)
        #expect(zeroTimeGlitch.maxCadence == 90)

        // 超生理上限毛刺：2 revs / 400 ticks (0.3906s) => 307.2 RPM (> 220 RPM)
        let over220Glitch = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 17, lastCrankEventTime: 3_448),
            at: baseDate.addingTimeInterval(2.9)
        )
        #expect(over220Glitch.currentCadence == 90)
        #expect(over220Glitch.averageCadence == 90)
        #expect(over220Glitch.maxCadence == 90)

        // 毛刺后下一条正常读数（从已推进锚点 17/3448 起算：2 revs / 1536 ticks = 1.5s => 80 RPM）干净恢复
        let recovered = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 19, lastCrankEventTime: 4_984),
            at: baseDate.addingTimeInterval(4.4)
        )
        #expect(recovered.currentCadence == 80)
        #expect(recovered.maxCadence == 90)
    }

    @Test("停脚滑行超过 3 秒自动归零且专业非零均踏频彻底排除 0 RPM 滑行段")
    func processorZerosAfterCoastingTimeoutAndExcludesCoastingFromAverageCadence() {
        var processor = CadenceMetricsProcessor()

        // 建立锚点
        processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 50, lastCrankEventTime: 2_000),
            at: baseDate
        )
        // 段 1：3.0 秒 @ 80 RPM（4 revs / 3072 ticks）
        processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 54, lastCrankEventTime: 5_072),
            at: baseDate.addingTimeInterval(3.0)
        )
        // 段 2：1.0 秒 @ 120 RPM（2 revs / 1024 ticks）
        // 非零时间加权均值 = (80*3 + 120*1) / 4 = 90 RPM（而非算术平均 100 RPM）
        let active = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 56, lastCrankEventTime: 6_096),
            at: baseDate.addingTimeInterval(4.0)
        )
        #expect(active.currentCadence == 120)
        #expect(active.averageCadence == 90)
        #expect(active.maxCadence == 120)

        // 停脚滑行 2.9 秒内收到重复包：尚未超 3.0 秒不误归零
        let beforeTimeout = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 56, lastCrankEventTime: 6_096),
            at: baseDate.addingTimeInterval(6.9)
        )
        #expect(beforeTimeout.currentCadence == 120)

        // 停脚满 3.1 秒（通过 tick 或重复包触发）：自动归零为 0 RPM，且均踏频仍稳守 90 RPM
        let afterTimeout = processor.tick(at: baseDate.addingTimeInterval(7.1))
        #expect(afterTimeout.currentCadence == 0)
        #expect(afterTimeout.averageCadence == 90)
        #expect(afterTimeout.maxCadence == 120)

        // 滑行 10 秒后重新开始踩踏：第一下先安全重锚，不把 10 秒死区算进均踏频
        let resumeStroke1 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 57, lastCrankEventTime: 16_336),
            at: baseDate.addingTimeInterval(14.0)
        )
        #expect(resumeStroke1.currentCadence == 0)
        #expect(resumeStroke1.averageCadence == 90)

        // 恢复踩踏后稳定 90 RPM（3 revs / 2048 ticks = 2.0s）：均踏频依然精确 90 RPM
        let resumeStroke2 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 60, lastCrankEventTime: 18_384),
            at: baseDate.addingTimeInterval(16.0)
        )
        #expect(resumeStroke2.currentCadence == 90)
        #expect(resumeStroke2.averageCadence == 90)
        #expect(resumeStroke2.maxCadence == 120)
    }

    @Test("暂停或断线超过 64 秒后调用 resetAnchorForResumeOrReconnect 不产生回绕假飙升且保留整场统计")
    func processorResetAnchorPreventsWrapSpikeAfterLongPauseAndPreservesSessionStats() {
        var processor = CadenceMetricsProcessor()

        processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 200, lastCrankEventTime: 10_000),
            at: baseDate
        )
        // 稳定 90 RPM（3 revs / 2048 ticks = 2.0s）
        let beforePause = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 203, lastCrankEventTime: 12_048),
            at: baseDate.addingTimeInterval(2.0)
        )
        #expect(beforePause.currentCadence == 90)
        #expect(beforePause.averageCadence == 90)
        #expect(beforePause.maxCadence == 90)

        // 模拟红灯手动暂停或蓝牙断线重连
        processor.resetAnchorForResumeOrReconnect()
        #expect(processor.currentCadence == nil)
        #expect(processor.averageCadence == 90)
        #expect(processor.maxCadence == 90)

        // 90 秒后（已跨越 64 秒 16-bit 时间回绕周期）重连收到首包：
        // 若不重锚，deltaRevs=50 / deltaTicks=300 会算出上千 RPM 假飙升；重锚后应仅记录新锚点
        let reconnectFirst = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 253, lastCrankEventTime: 12_348),
            at: baseDate.addingTimeInterval(92.0)
        )
        #expect(reconnectFirst.currentCadence == nil)
        #expect(reconnectFirst.averageCadence == 90)
        #expect(reconnectFirst.maxCadence == 90)

        // 重连后第二包：2 revs / 1280 ticks (1.25s) => 96 RPM
        let reconnectSecond = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 255, lastCrankEventTime: 13_628),
            at: baseDate.addingTimeInterval(93.25)
        )
        #expect(reconnectSecond.currentCadence == 96)
        #expect(reconnectSecond.maxCadence == 96)
        // 整场有效加权均值：(90*2.0 + 96*1.25) / 3.25 = 300 / 3.25 = 92.31 -> 92 RPM
        #expect(reconnectSecond.averageCadence == 92)
    }

    @Test("ingest(rawData:at:) 端到端串联解析与状态机并透传纯速度模式告警")
    func rawDataIngestIntegratesParserAndProcessor() {
        var processor = CadenceMetricsProcessor()

        let speedResult = processor.ingest(
            rawData: makeSpeedOnlyPacket(wheelRevs: 500, wheelEventTime: 1024),
            at: baseDate
        )
        #expect(speedResult.parseResult == .speedModeOnly)
        #expect(speedResult.snapshot.currentCadence == nil)

        let p1 = processor.ingest(
            rawData: makeCrankOnlyPacket(revs: 10, eventTime: 1_000),
            at: baseDate.addingTimeInterval(1.0)
        )
        #expect(p1.parseResult == .crank(BLECSCCrankMeasurement(cumulativeCrankRevolutions: 10, lastCrankEventTime: 1_000)))
        #expect(p1.snapshot.currentCadence == nil)

        let p2 = processor.ingest(
            rawData: makeWheelAndCrankPacket(wheelRevs: 999, wheelEventTime: 4_000, crankRevs: 13, crankEventTime: 3_048),
            at: baseDate.addingTimeInterval(3.0)
        )
        #expect(p2.snapshot.currentCadence == 90)
        #expect(p2.snapshot.averageCadence == 90)
        #expect(p2.snapshot.maxCadence == 90)
    }

    @Test("低踏频爬坡（40–55 RPM）穿插 1Hz 重复包绝不闪零，且丢包 2–3 秒后多圈均值精确")
    func lowCadenceDuplicatePacketsNeverFlashZeroAndDroppedPacketsAverageAccurately() throws {
        var processor = CadenceMetricsProcessor()

        // 45 RPM：每圈 4/3 秒（1365.33 ticks -> 取 1365 ticks，约 45.01 RPM）
        processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 20, lastCrankEventTime: 10_000),
            at: baseDate
        )

        // t+1.33s：第 1 圈完成 -> 45 RPM
        let rev1 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 21, lastCrankEventTime: 11_365),
            at: baseDate.addingTimeInterval(1.33)
        )
        #expect(rev1.currentCadence == 45)

        // t+2.33s：1Hz 重复包（尚未转完下一圈，deltaRevs == 0）；即使异常固件漂移 eventTime，也绝不污染锚点或闪零
        let dup1 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 21, lastCrankEventTime: 12_389),
            at: baseDate.addingTimeInterval(2.33)
        )
        #expect(dup1.currentCadence == 45)

        // t+2.67s：第 2 圈完成（相对原锚点 11_365 经过 1365 ticks）-> 连续平稳 45 RPM
        let rev2 = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 22, lastCrankEventTime: 12_730),
            at: baseDate.addingTimeInterval(2.67)
        )
        #expect(rev2.currentCadence == 45)

        // 模拟蓝牙丢包 2.5 秒（跨越 2 圈，按 48 RPM 计算：2 revs / 2.5s = 2560 ticks -> 48 RPM）
        let droppedRecovery = processor.ingest(
            BLECSCCrankMeasurement(cumulativeCrankRevolutions: 24, lastCrankEventTime: 15_290),
            at: baseDate.addingTimeInterval(5.17)
        )
        #expect(droppedRecovery.currentCadence == 48)
        #expect(droppedRecovery.maxCadence == 48)

        // 停脚满 3.05 秒后才归零
        let stillHolding = processor.tick(at: baseDate.addingTimeInterval(8.0))
        #expect(stillHolding.currentCadence == 48)
        let coastZero = processor.tick(at: baseDate.addingTimeInterval(8.22))
        #expect(coastZero.currentCadence == 0)
    }

    @Test("跨模块非零均踏频与峰值踏频在 CadenceMetricsProcessor、RideAnalyticsProcessor 与 RideCropProcessor 中 100% 自洽")
    func crossModuleCadenceSummaryIsConsistentAcrossAnalyticsAndCrop() throws {
        let points: [TrackPoint] = [
            TrackPoint(timestamp: baseDate.addingTimeInterval(0), latitude: 31.5700, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.0, estimatedPower: 180, distanceFromStart: 0, cadence: 80),
            TrackPoint(timestamp: baseDate.addingTimeInterval(1), latitude: 31.5701, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.2, estimatedPower: 190, distanceFromStart: 8, cadence: 90),
            TrackPoint(timestamp: baseDate.addingTimeInterval(2), latitude: 31.5702, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.5, estimatedPower: 0, distanceFromStart: 16, cadence: 0),
            TrackPoint(timestamp: baseDate.addingTimeInterval(3), latitude: 31.5703, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 8.3, estimatedPower: 185, distanceFromStart: 24, cadence: nil),
            TrackPoint(timestamp: baseDate.addingTimeInterval(4), latitude: 31.5704, longitude: 120.2800, altitude: 10, horizontalAccuracy: 5, speed: 9.0, estimatedPower: 220, distanceFromStart: 33, cadence: 100),
        ]

        let direct = CadenceMetricsProcessor.summarize(trackPoints: points)
        let analytics = RideAnalyticsSnapshot.build(from: points)
        let cropped = try RideCropProcessor.crop(
            trackPoints: points,
            startIndex: 0,
            endIndex: points.count - 1,
            settings: .default
        )

        // 仅统计 80、90、100（排除 0 与 nil）：均值 90，峰值 100
        #expect(direct.averageCadence == 90)
        #expect(direct.maxCadence == 100)
        #expect(analytics.robustAverageCadence == direct.averageCadence)
        #expect(analytics.robustMaxCadence == direct.maxCadence)
        #expect(cropped.averageCadence == direct.averageCadence)
        #expect(cropped.maxCadence == direct.maxCadence)
    }
}

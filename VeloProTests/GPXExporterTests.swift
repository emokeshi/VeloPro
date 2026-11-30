//
//  GPXExporterTests.swift
//  VeloProTests
//
//  覆盖 GPXExporter 标准 GPX 1.1 导出服务：
//  - GPX 1.1 根标签、命名空间与 ISO-8601 UTC 时间戳格式
//  - 经纬度、海拔、Garmin TrackPointExtension (<gpxtpx:hr>) 与 <power> 扩展
//  - 骑行标题包含 & < > " ' 时的 XML 转义与 XMLParser 零错误解析校验
//  - 空轨迹、无效坐标及缺失心率字段的边界处理
//  - 临时文件导出与非法文件名字符清理
//

import Foundation
import Testing
@testable import VeloPro

@Suite("GPX 1.1 导出服务测试")
struct GPXExporterTests {
    private let exporter = GPXExporter()
    private let fixedStartDate = Date(timeIntervalSince1970: 1_763_800_255) // 2025-11-22T08:30:55Z

    private func makePoint(
        offsetSeconds: TimeInterval,
        latitude: Double = 31.2304167,
        longitude: Double = 121.4737012,
        altitude: Double = 42.6,
        heartRate: Int? = 156,
        power: Double = 214.6,
        cadence: Int? = nil
    ) -> TrackPoint {
        TrackPoint(
            timestamp: fixedStartDate.addingTimeInterval(offsetSeconds),
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            horizontalAccuracy: 4.5,
            speed: 8.5,
            heartRate: heartRate,
            estimatedPower: power,
            grade: 1.5,
            distanceFromStart: offsetSeconds * 8.5,
            cadence: cadence
        )
    }

    @Test("GPX 1.1 根标签、命名空间与 ISO-8601 UTC 时间戳格式正确")
    func generatesValidGPX11RootNamespacesAndUTCTimestamps() throws {
        let points = [
            makePoint(offsetSeconds: 0),
            makePoint(offsetSeconds: 5, latitude: 31.2310, longitude: 121.4742, altitude: 45.2, heartRate: 162, power: 238.4),
        ]

        let data = try exporter.generateGPXData(title: "上午骑行", startDate: fixedStartDate, trackPoints: points)
        let xmlString = try #require(String(data: data, encoding: .utf8))

        #expect(xmlString.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"))
        #expect(xmlString.contains("<gpx version=\"1.1\""))
        #expect(xmlString.contains("xmlns=\"http://www.topografix.com/GPX/1/1\""))
        #expect(xmlString.contains("xmlns:gpxtpx=\"http://www.garmin.com/xmlschemas/TrackPointExtension/v1\""))

        let parsed = try GPXTestXMLParser.parse(data: data)
        #expect(parsed.rootAttributes["version"] == "1.1")
        #expect(parsed.rootAttributes["xmlns"] == "http://www.topografix.com/GPX/1/1")
        #expect(parsed.rootAttributes["xmlns:gpxtpx"] == "http://www.garmin.com/xmlschemas/TrackPointExtension/v1")

        #expect(parsed.metadataName == "上午骑行")
        #expect(parsed.metadataTime == "2025-11-22T08:30:55Z")
        #expect(parsed.trackName == "上午骑行")

        let utcRegex = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/
        #expect(parsed.metadataTime?.wholeMatch(of: utcRegex) != nil)
        #expect(parsed.trackPoints.count == 2)
        #expect(parsed.trackPoints[0].time == "2025-11-22T08:30:55Z")
        #expect(parsed.trackPoints[1].time == "2025-11-22T08:31:00Z")
        for point in parsed.trackPoints {
            #expect(point.time?.wholeMatch(of: utcRegex) != nil)
        }
    }

    @Test("轨迹点正确输出经纬度、海拔、<gpxtpx:hr> 心率扩展与 <power> 功率扩展")
    func writesCoordinatesElevationHeartRateAndPowerExtensions() throws {
        let points = [
            makePoint(
                offsetSeconds: 0,
                latitude: 30.2741512,
                longitude: 120.1551489,
                altitude: 128.4,
                heartRate: 148,
                power: 199.6
            ),
            makePoint(
                offsetSeconds: 1,
                latitude: 30.2742600,
                longitude: 120.1552600,
                altitude: -3.2,
                heartRate: 171,
                power: 312.2
            ),
        ]

        let data = try exporter.generateGPXData(title: "龙井爬坡", startDate: fixedStartDate, trackPoints: points)
        let parsed = try GPXTestXMLParser.parse(data: data)

        #expect(parsed.trackPoints.count == 2)

        let first = parsed.trackPoints[0]
        #expect(first.lat == "30.2741512")
        #expect(first.lon == "120.1551489")
        #expect(first.ele == "128.4")
        #expect(first.heartRate == "148")
        #expect(first.power == "200")
        #expect(first.hasTrackPointExtensionContainer)

        let second = parsed.trackPoints[1]
        #expect(second.lat == "30.2742600")
        #expect(second.lon == "120.1552600")
        #expect(second.ele == "-3.2")
        #expect(second.heartRate == "171")
        #expect(second.power == "312")
        #expect(second.hasTrackPointExtensionContainer)
    }

    @Test("骑行标题包含 XML 特殊字符 & < > \" ' 时正确转义并通过 XMLParser 校验")
    func escapesSpecialXMLCharactersInTitleAndValidatesWithXMLParser() throws {
        let trickyTitle = "晨骑 & 爬坡 <测试> \"A\" 'B'"
        let points = [makePoint(offsetSeconds: 0)]

        let data = try exporter.generateGPXData(title: trickyTitle, startDate: fixedStartDate, trackPoints: points)
        let xmlString = try #require(String(data: data, encoding: .utf8))

        #expect(xmlString.contains("&amp;"))
        #expect(xmlString.contains("&lt;测试&gt;"))
        #expect(xmlString.contains("&quot;A&quot;"))
        #expect(xmlString.contains("&apos;B&apos;"))

        let parsed = try GPXTestXMLParser.parse(data: data)
        #expect(parsed.metadataName == trickyTitle)
        #expect(parsed.trackName == trickyTitle)
    }

    @Test("空轨迹与缺失心率字段的边界处理正确")
    func handlesEmptyTracksAndMissingHeartRateGracefully() async throws {
        #expect(throws: GPXExportError.emptyTrackPoints) {
            try exporter.generateGPXData(title: "空轨迹", startDate: fixedStartDate, trackPoints: [])
        }

        let invalidPoint = TrackPoint(
            timestamp: fixedStartDate,
            latitude: .nan,
            longitude: 121.4,
            altitude: 10,
            horizontalAccuracy: 5,
            speed: 5
        )
        #expect(throws: GPXExportError.emptyTrackPoints) {
            try exporter.generateGPXData(title: "无效坐标", startDate: fixedStartDate, trackPoints: [invalidPoint])
        }

        let noHRPoint = makePoint(offsetSeconds: 0, heartRate: nil, power: 185.4)
        let withHRPoint = makePoint(offsetSeconds: 1, heartRate: 154, power: -12.0)

        let data = try exporter.generateGPXData(
            title: "无心率混合测试",
            startDate: fixedStartDate,
            trackPoints: [noHRPoint, withHRPoint]
        )
        let parsed = try GPXTestXMLParser.parse(data: data)

        #expect(parsed.trackPoints.count == 2)
        #expect(parsed.trackPoints[0].heartRate == nil)
        #expect(!parsed.trackPoints[0].hasTrackPointExtensionContainer)
        #expect(parsed.trackPoints[0].power == "185")

        #expect(parsed.trackPoints[1].heartRate == "154")
        #expect(parsed.trackPoints[1].hasTrackPointExtensionContainer)
        #expect(parsed.trackPoints[1].power == "0")
    }

    @Test("导出临时文件清理非法路径字符且文件内容可完整解析")
    func exportsTemporaryFileWithSanitizedFilename() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "VeloProGPXTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let isolatedExporter = GPXExporter(outputDirectoryURL: tempDir)
        let payload = RideUploadPayload(
            id: UUID(),
            title: "夜骑 / 西山: 爬坡*?\"<>|..",
            startDate: fixedStartDate,
            endDate: fixedStartDate.addingTimeInterval(600),
            totalDistance: 4500,
            movingTime: 600,
            elapsedTime: 620,
            totalElevationGain: 110,
            totalElevationLoss: 90,
            averageMovingSpeed: 7.5,
            maxSpeed: 12.2,
            averageHeartRate: 155,
            maxHeartRate: 176,
            averagePower: 210,
            maxPower: 380,
            activeCalories: 150,
            heartRateZoneSeconds: HeartRateZone.zeroRawDistribution,
            updatedAt: fixedStartDate,
            trackPoints: [
                makePoint(offsetSeconds: 0, heartRate: 145, power: 190),
                makePoint(offsetSeconds: 10, heartRate: 165, power: 240),
            ]
        )

        let fileURL = try await isolatedExporter.exportGPXFile(for: payload)
        let filename = fileURL.lastPathComponent

        #expect(FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)))
        #expect(filename.hasPrefix("VeloPro_"))
        #expect(filename.hasSuffix(".gpx"))
        #expect(!filename.contains("/"))
        #expect(!filename.contains(":"))
        #expect(!filename.contains("*"))
        #expect(!filename.contains("?"))
        #expect(!filename.contains("\""))
        #expect(!filename.contains("<"))
        #expect(!filename.contains(">"))
        #expect(!filename.contains("|"))

        let fileData = try Data(contentsOf: fileURL)
        let parsed = try GPXTestXMLParser.parse(data: fileData)
        #expect(parsed.metadataName == payload.title)
        #expect(parsed.trackPoints.count == 2)
    }

    @Test("轨迹点含踏频时标准输出 <gpxtpx:cad>，无踏频或越界踏频时不输出该标签")
    func writesStandardGpxtpxCadenceExtensionWhenPresentAndOmitsWhenAbsent() throws {
        let points = [
            // 同时含心率与踏频
            makePoint(offsetSeconds: 0, heartRate: 152, power: 210, cadence: 88),
            // 仅含踏频（无心率）
            makePoint(offsetSeconds: 1, heartRate: nil, power: 195, cadence: 92),
            // 含 0 RPM 滑行踏频（即使轨迹点带残留 EMA 功率，导出也严格门控为 0 W）
            makePoint(offsetSeconds: 2, heartRate: 140, power: 142, cadence: 0),
            // 无心率无踏频 -> 不输出 TrackPointExtension
            makePoint(offsetSeconds: 3, heartRate: nil, power: 180, cadence: nil),
            // 超出生理上限 (> 220 RPM) 的异常踏频 -> 不输出 <gpxtpx:cad>
            makePoint(offsetSeconds: 4, heartRate: nil, power: 180, cadence: 260),
        ]

        let data = try exporter.generateGPXData(title: "踏频标准导出", startDate: fixedStartDate, trackPoints: points)
        let xmlString = try #require(String(data: data, encoding: .utf8))
        #expect(xmlString.contains("<gpxtpx:cad>88</gpxtpx:cad>"))
        #expect(xmlString.contains("<gpxtpx:cad>92</gpxtpx:cad>"))
        #expect(xmlString.contains("<gpxtpx:cad>0</gpxtpx:cad>"))
        #expect(!xmlString.contains("<gpxtpx:cad>260</gpxtpx:cad>"))

        let parsed = try GPXTestXMLParser.parse(data: data)
        #expect(parsed.trackPoints.count == 5)

        #expect(parsed.trackPoints[0].hasTrackPointExtensionContainer)
        #expect(parsed.trackPoints[0].heartRate == "152")
        #expect(parsed.trackPoints[0].cadence == "88")
        #expect(parsed.trackPoints[0].power == "210")

        #expect(parsed.trackPoints[1].hasTrackPointExtensionContainer)
        #expect(parsed.trackPoints[1].heartRate == nil)
        #expect(parsed.trackPoints[1].cadence == "92")

        #expect(parsed.trackPoints[2].hasTrackPointExtensionContainer)
        #expect(parsed.trackPoints[2].heartRate == "140")
        #expect(parsed.trackPoints[2].cadence == "0")
        #expect(parsed.trackPoints[2].power == "0")

        #expect(!parsed.trackPoints[3].hasTrackPointExtensionContainer)
        #expect(parsed.trackPoints[3].heartRate == nil)
        #expect(parsed.trackPoints[3].cadence == nil)
        #expect(parsed.trackPoints[3].power == "180")

        #expect(!parsed.trackPoints[4].hasTrackPointExtensionContainer)
        #expect(parsed.trackPoints[4].cadence == nil)
    }
}

// MARK: - XMLParser 测试校验器

private struct ParsedTrackPoint {
    var lat: String?
    var lon: String?
    var ele: String?
    var time: String?
    var heartRate: String?
    var cadence: String?
    var power: String?
    var hasTrackPointExtensionContainer: Bool = false
}

private struct ParsedGPXDocument {
    var rootAttributes: [String: String] = [:]
    var metadataName: String?
    var metadataTime: String?
    var trackName: String?
    var trackPoints: [ParsedTrackPoint] = []
}

private nonisolated enum GPXParserTestError: Error {
    case parseFailed(Error?)
}

private nonisolated final class GPXTestXMLParser: NSObject, XMLParserDelegate {
    private var document = ParsedGPXDocument()
    private var elementStack: [String] = []
    private var currentText = ""
    private var currentPoint: ParsedTrackPoint?
    private var parseError: Error?

    static func parse(data: Data) throws -> ParsedGPXDocument {
        let delegate = GPXTestXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        let success = parser.parse()
        if !success || delegate.parseError != nil || parser.parserError != nil {
            throw GPXParserTestError.parseFailed(delegate.parseError ?? parser.parserError)
        }
        return delegate.document
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        elementStack.append(elementName)
        currentText = ""

        if elementName == "gpx", elementStack.count == 1 {
            document.rootAttributes = attributeDict
        } else if elementName == "trkpt" {
            currentPoint = ParsedTrackPoint(
                lat: attributeDict["lat"],
                lon: attributeDict["lon"]
            )
        } else if elementName == "gpxtpx:TrackPointExtension" {
            currentPoint?.hasTrackPointExtensionContainer = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if elementStack == ["gpx", "metadata", "name"] {
            document.metadataName = value
        } else if elementStack == ["gpx", "metadata", "time"] {
            document.metadataTime = value
        } else if elementStack == ["gpx", "trk", "name"] {
            document.trackName = value
        } else if elementStack.contains("trkpt") {
            switch elementName {
            case "ele":
                currentPoint?.ele = value
            case "time":
                currentPoint?.time = value
            case "gpxtpx:hr":
                currentPoint?.heartRate = value
            case "gpxtpx:cad":
                currentPoint?.cadence = value
            case "power":
                currentPoint?.power = value
            case "trkpt":
                if let point = currentPoint {
                    document.trackPoints.append(point)
                    currentPoint = nil
                }
            default:
                break
            }
        }

        _ = elementStack.popLast()
        currentText = ""
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError
    }
}

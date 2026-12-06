//
//  GPXExporter.swift
//  VeloPro
//
//  标准 GPX 1.1 轨迹导出服务：
//  - 声明 GPX 1.1 与 Garmin TrackPointExtension v1 命名空间
//  - 输出 ISO-8601 UTC 时间戳、WGS-84 经纬度、海拔、心率 (<gpxtpx:hr>)、踏频 (<gpxtpx:cad>) 与功率 (<power>)
//  - 对 XML 特殊字符及导出文件名中的非法路径字符做安全处理
//

import Foundation

/// GPX 导出错误类型。
nonisolated enum GPXExportError: LocalizedError, Sendable, Equatable {
    case emptyTrackPoints
    case invalidUTF8Encoding

    nonisolated var errorDescription: String? {
        switch self {
        case .emptyTrackPoints:
            "没有可导出的有效轨迹点"
        case .invalidUTF8Encoding:
            "GPX 数据编码失败"
        }
    }
}

/// 标准 GPX 1.1 文件导出实现（支持 Strava 与 Garmin Connect 导入识别）。
nonisolated struct GPXExporter: GPXExportServiceProtocol, Sendable {
    static let gpxNamespace = "http://www.topografix.com/GPX/1/1"
    static let garminTrackPointExtensionNamespace = "http://www.garmin.com/xmlschemas/TrackPointExtension/v1"
    static let xmlSchemaInstanceNamespace = "http://www.w3.org/2001/XMLSchema-instance"

    static let temporaryExportDirectoryName = "VeloProGPXExports"
    static let staleTemporaryExportAgeSeconds: TimeInterval = 3600

    private let outputDirectoryURL: URL?

    init(outputDirectoryURL: URL? = nil) {
        self.outputDirectoryURL = outputDirectoryURL
    }

    static func defaultTemporaryExportDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: temporaryExportDirectoryName, directoryHint: .isDirectory)
    }

    /// 安全删除由默认临时分享目录导出的 `.gpx` 文件（绝不误删外部自定义目录文件）。
    static func cleanupTemporaryExportedFile(at url: URL) {
        let managedDirPath = defaultTemporaryExportDirectoryURL().standardizedFileURL.path(percentEncoded: false)
        let targetPath = url.standardizedFileURL.path(percentEncoded: false)
        guard targetPath.hasPrefix(managedDirPath + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 清理默认临时分享目录中早于 `maxAgeSeconds` 的残留 `.gpx` 文件（兜底异常闪退残留）。
    static func cleanupStaleTemporaryExports(
        maxAgeSeconds: TimeInterval = GPXExporter.staleTemporaryExportAgeSeconds,
        now: Date = Date()
    ) {
        let directory = defaultTemporaryExportDirectoryURL()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = now.addingTimeInterval(-max(0, maxAgeSeconds))
        for fileURL in entries where fileURL.pathExtension.lowercased() == "gpx" {
            let modified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified <= cutoff {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    func generateGPXData(title: String, startDate: Date, trackPoints: [TrackPoint]) throws -> Data {
        let validPoints = trackPoints.filter(Self.isValidCoordinatePoint)
        guard !validPoints.isEmpty else {
            throw GPXExportError.emptyTrackPoints
        }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmedTitle.isEmpty ? "骑行" : trimmedTitle
        let escapedTitle = Self.escapeXML(resolvedTitle)

        let isoFormatter = Self.makeISO8601UTCFormatter()
        let posixLocale = Locale(identifier: "en_US_POSIX")
        let metadataTime = isoFormatter.string(from: startDate)

        var xml = String()
        xml.reserveCapacity(512 + validPoints.count * 240)

        xml.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
        xml.append(
            "<gpx version=\"1.1\" creator=\"VeloPro\" "
                + "xmlns=\"\(Self.gpxNamespace)\" "
                + "xmlns:xsi=\"\(Self.xmlSchemaInstanceNamespace)\" "
                + "xmlns:gpxtpx=\"\(Self.garminTrackPointExtensionNamespace)\" "
                + "xsi:schemaLocation=\"\(Self.gpxNamespace) http://www.topografix.com/GPX/1/1/gpx.xsd "
                + "\(Self.garminTrackPointExtensionNamespace) https://www8.garmin.com/xmlschemas/TrackPointExtensionv1.xsd\">\n"
        )
        xml.append("  <metadata>\n")
        xml.append("    <name>\(escapedTitle)</name>\n")
        xml.append("    <time>\(metadataTime)</time>\n")
        xml.append("  </metadata>\n")
        xml.append("  <trk>\n")
        xml.append("    <name>\(escapedTitle)</name>\n")
        xml.append("    <type>cycling</type>\n")
        xml.append("    <trkseg>\n")

        for point in validPoints {
            let latString = String(format: "%.7f", locale: posixLocale, point.latitude)
            let lonString = String(format: "%.7f", locale: posixLocale, point.longitude)
            let safeAltitude = point.altitude.isFinite ? point.altitude : 0
            let eleString = String(format: "%.1f", locale: posixLocale, safeAltitude)
            let timeString = isoFormatter.string(from: point.timestamp)
            let rawPower = point.cadence == 0 ? 0 : point.estimatedPower
            let safePower = rawPower.isFinite ? max(0, rawPower) : 0
            let powerWatts = Int(safePower.rounded())

            let validHeartRate: Int? = if let heartRate = point.heartRate, heartRate > 0 {
                heartRate
            } else {
                nil
            }
            let validCadence: Int? = if let cadence = point.cadence,
                cadence >= 0,
                Double(cadence) <= CadenceMetricsProcessor.maxValidRPM {
                cadence
            } else {
                nil
            }

            xml.append("      <trkpt lat=\"\(latString)\" lon=\"\(lonString)\">\n")
            xml.append("        <ele>\(eleString)</ele>\n")
            xml.append("        <time>\(timeString)</time>\n")
            xml.append("        <extensions>\n")
            if validHeartRate != nil || validCadence != nil {
                xml.append("          <gpxtpx:TrackPointExtension>\n")
                if let heartRate = validHeartRate {
                    xml.append("            <gpxtpx:hr>\(heartRate)</gpxtpx:hr>\n")
                }
                if let cadence = validCadence {
                    xml.append("            <gpxtpx:cad>\(cadence)</gpxtpx:cad>\n")
                }
                xml.append("          </gpxtpx:TrackPointExtension>\n")
            }
            xml.append("          <power>\(powerWatts)</power>\n")
            xml.append("        </extensions>\n")
            xml.append("      </trkpt>\n")
        }

        xml.append("    </trkseg>\n")
        xml.append("  </trk>\n")
        xml.append("</gpx>\n")

        guard let data = xml.data(using: .utf8) else {
            throw GPXExportError.invalidUTF8Encoding
        }
        return data
    }

    func exportGPXFile(for payload: RideUploadPayload) async throws -> URL {
        try exportGPXFile(
            title: payload.title,
            startDate: payload.startDate,
            trackPoints: payload.trackPoints
        )
    }

    /// 将骑行轨迹导出为临时目录下的标准 `.gpx` 文件并返回文件 URL。
    func exportGPXFile(title: String, startDate: Date, trackPoints: [TrackPoint]) throws -> URL {
        let data = try generateGPXData(title: title, startDate: startDate, trackPoints: trackPoints)
        let directory: URL
        if let outputDirectoryURL {
            directory = outputDirectoryURL
        } else {
            Self.cleanupStaleTemporaryExports()
            directory = Self.defaultTemporaryExportDirectoryURL()
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fileName = Self.makeSafeFilename(title: title, startDate: startDate)
        let fileURL = directory.appending(path: fileName, directoryHint: .notDirectory)
        try data.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    // MARK: - 格式化与安全转义辅助方法

    static func escapeXML(_ string: String) -> String {
        var escaped = string
        escaped = escaped.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "'", with: "&apos;")
        return escaped
    }

    static func makeSafeFilename(
        title: String,
        startDate: Date,
        timeZone: TimeZone = .current
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = Calendar(identifier: .gregorian)
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = timeZone
        dateFormatter.dateFormat = "yyyyMMdd"
        let datePart = dateFormatter.string(from: startDate)

        let illegalCharacters = CharacterSet(charactersIn: "/\\:*?\"<>|")
            .union(.controlCharacters)
            .union(.newlines)

        let cleanedScalars = title.unicodeScalars.map { scalar -> String in
            if illegalCharacters.contains(scalar) {
                return "_"
            }
            return String(scalar)
        }.joined()

        var sanitizedTitle = cleanedScalars
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "._")))

        while sanitizedTitle.contains("__") {
            sanitizedTitle = sanitizedTitle.replacingOccurrences(of: "__", with: "_")
        }

        if sanitizedTitle.count > 50 {
            sanitizedTitle = String(sanitizedTitle.prefix(50))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "._")))
        }

        let finalTitle = sanitizedTitle.isEmpty ? "骑行" : sanitizedTitle
        return "VeloPro_\(datePart)_\(finalTitle).gpx"
    }

    private static func makeISO8601UTCFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }

    private static func isValidCoordinatePoint(_ point: TrackPoint) -> Bool {
        point.latitude.isFinite
            && point.longitude.isFinite
            && (-90.0...90.0).contains(point.latitude)
            && (-180.0...180.0).contains(point.longitude)
    }
}

//
//  RideSharePosterExporter.swift
//  VeloPro
//
//  骑行海报 @3x 超清渲染导出与相册无损写入服务：
//  - 通过 SwiftUI ImageRenderer(scale: 3.0, isOpaque: true) 输出精确像素尺寸的无损 UIImage 与 PNG Data
//    （4:5 -> 1200×1500，9:16 -> 1080×1920）
//  - 支持写入临时分享文件（VeloPro_yyyyMMdd_HHmm.png）供系统分享面板调用
//  - 通过 PHPhotoLibrary (.addOnly) 与 PHAssetCreationRequest 无损保存至系统相册
//

import CoreGraphics
import Foundation
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 骑行海报渲染导出错误定义。
nonisolated enum RideSharePosterExportError: Error, LocalizedError, Sendable, Equatable {
    case renderFailed
    case pngEncodingFailed
    case temporaryFileWriteFailed
    case photoLibraryUnauthorized
    case photoLibrarySaveFailed(String)

    var errorDescription: String? {
        switch self {
        case .renderFailed:
            return "海报图像渲染失败，请重试。"
        case .pngEncodingFailed:
            return "海报 PNG 编码失败，请重试。"
        case .temporaryFileWriteFailed:
            return "无法生成临时分享图片文件。"
        case .photoLibraryUnauthorized:
            return "未获得相册写入权限，请在系统设置中允许 VeloPro 添加照片。"
        case .photoLibrarySaveFailed(let reason):
            return "保存到相册失败：\(reason)"
        }
    }
}

/// 骑行海报 `@3x` 渲染产出结果。
nonisolated struct RideSharePosterExportResult: Sendable {
    let image: UIImage
    let pngData: Data
    let pixelWidth: Int
    let pixelHeight: Int
}

/// 骑行海报超清渲染、临时分享文件与系统相册写入器。
enum RideSharePosterExporter {
    /// PNG 文件头标准 8 字节魔数。
    nonisolated static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// 将 `RideSharePosterCanvasView` 以 `@3x` 离屏渲染为精确像素尺寸的无损 `UIImage` 与 `PNG Data`。
    @MainActor
    static func renderPoster(
        payload: RideSharePosterPayload,
        configuration: RideSharePosterConfiguration,
        mapImage: UIImage? = nil,
        userPhoto: UIImage? = nil
    ) throws -> RideSharePosterExportResult {
        let canvasSize = configuration.aspectRatio.canvasSize
        let exportScale = configuration.aspectRatio.exportScale

        let content = RideSharePosterCanvasView(
            payload: payload,
            configuration: configuration,
            mapImage: mapImage,
            userPhoto: userPhoto
        )

        let renderer = ImageRenderer(content: content)
        renderer.scale = exportScale
        renderer.isOpaque = true
        renderer.proposedSize = ProposedViewSize(canvasSize)

        guard let cgImage = renderer.cgImage else {
            throw RideSharePosterExportError.renderFailed
        }

        let image = UIImage(cgImage: cgImage, scale: exportScale, orientation: .up)
        guard let pngData = image.pngData(), !pngData.isEmpty else {
            throw RideSharePosterExportError.pngEncodingFailed
        }

        return RideSharePosterExportResult(
            image: image,
            pngData: pngData,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height
        )
    }

    /// 异步离屏渲染海报：仅在 `@MainActor` 抓取 `CGImage`，将耗时 `@3x` PNG 编码卸载至后台 `Task.detached`，避免主线程卡死。
    @MainActor
    static func renderPosterAsync(
        payload: RideSharePosterPayload,
        configuration: RideSharePosterConfiguration,
        mapImage: UIImage? = nil,
        userPhoto: UIImage? = nil
    ) async throws -> RideSharePosterExportResult {
        let canvasSize = configuration.aspectRatio.canvasSize
        let exportScale = configuration.aspectRatio.exportScale

        let content = RideSharePosterCanvasView(
            payload: payload,
            configuration: configuration,
            mapImage: mapImage,
            userPhoto: userPhoto
        )

        let renderer = ImageRenderer(content: content)
        renderer.scale = exportScale
        renderer.isOpaque = true
        renderer.proposedSize = ProposedViewSize(canvasSize)

        guard let cgImage = renderer.cgImage else {
            throw RideSharePosterExportError.renderFailed
        }

        let image = UIImage(cgImage: cgImage, scale: exportScale, orientation: .up)
        let width = cgImage.width
        let height = cgImage.height
        let pngData = try await Task.detached(priority: .userInitiated) {
            guard let data = image.pngData(), !data.isEmpty else {
                throw RideSharePosterExportError.pngEncodingFailed
            }
            return data
        }.value

        return RideSharePosterExportResult(
            image: image,
            pngData: pngData,
            pixelWidth: width,
            pixelHeight: height
        )
    }

    /// 生成规范的无冲突海报导出文件名（如 `VeloPro_20261201_0732.png`）。
    nonisolated static func suggestedFilename(
        for date: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let year = comps.year ?? 2026
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        return String(format: "VeloPro_%04d%02d%02d_%02d%02d.png", year, month, day, hour, minute)
    }

    /// 将无损 PNG 写入临时目录供系统分享面板使用。
    nonisolated static func writeTemporaryPNGFile(
        _ pngData: Data,
        date: Date = Date(),
        calendar: Calendar = .current,
        directory: URL? = nil
    ) throws -> URL {
        guard !pngData.isEmpty else {
            throw RideSharePosterExportError.pngEncodingFailed
        }

        let baseDirectory = directory ?? FileManager.default.temporaryDirectory
        let filename = suggestedFilename(for: date, calendar: calendar)
        let fileURL = baseDirectory.appending(path: filename, directoryHint: .notDirectory)

        do {
            try FileManager.default.createDirectory(
                at: baseDirectory,
                withIntermediateDirectories: true
            )
            try pngData.write(to: fileURL, options: [.atomic])
            return fileURL
        } catch {
            throw RideSharePosterExportError.temporaryFileWriteFailed
        }
    }

    /// 请求仅添加照片权限（`.addOnly`）并将无损 PNG 数据写入系统相册。
    static func saveToPhotoLibrary(pngData: Data) async throws {
        guard !pngData.isEmpty else {
            throw RideSharePosterExportError.pngEncodingFailed
        }

        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }

        guard status == .authorized || status == .limited else {
            throw RideSharePosterExportError.photoLibraryUnauthorized
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.png.identifier
                request.addResource(with: .photo, data: pngData, options: options)
            }
        } catch {
            throw RideSharePosterExportError.photoLibrarySaveFailed(error.localizedDescription)
        }
    }
}

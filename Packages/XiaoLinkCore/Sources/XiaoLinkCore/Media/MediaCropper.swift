@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 居中变焦与画幅裁剪规格（对齐 Android xiaolink MediaCrop.kt；不修改原文件）
public struct CropSpec: Equatable, Sendable {
    public enum Aspect: String, CaseIterable, Identifiable, Sendable {
        case original
        case wide
        case photo
        case square

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .original: return L("原比例", "Original")
            case .wide: return "16:9"
            case .photo: return "3:2"
            case .square: return "1:1"
            }
        }

        public var ratio: Double? {
            switch self {
            case .original: return nil
            case .wide: return 16.0 / 9.0
            case .photo: return 1.5
            case .square: return 1.0
            }
        }
    }

    public static let zooms: [Double] = [1.0, 1.25, 1.5, 2.0]

    public var zoom: Double
    public var aspect: Aspect

    public init(zoom: Double = 1.0, aspect: Aspect = .original) {
        self.zoom = max(1.0, zoom)
        self.aspect = aspect
    }

    public var isNone: Bool { zoom <= 1.0 && aspect == .original }

    public static func zoomLabel(_ z: Double) -> String {
        if z.truncatingRemainder(dividingBy: 1.0) == 0 {
            return "\(Int(z))x"
        }
        return "\(z)x"
    }

    public var suffix: String {
        let zPart = "crop\(Self.zoomLabel(zoom))"
        if aspect.ratio != nil {
            return "\(zPart)-\(aspect.label.replacingOccurrences(of: ":", with: "x"))"
        }
        return zPart
    }

    /// 计算居中裁切矩形（宽高取偶数满足视频编码器约束；竖拍画幅自动翻转目标比例）
    public func rect(width: Int, height: Int) -> CGRect {
        precondition(width > 0 && height > 0, "Empty frame")
        var w = Double(width)
        var h = Double(height)
        if let r = aspect.ratio {
            let targetRatio = height > width ? (1.0 / r) : r
            if w / h > targetRatio {
                w = h * targetRatio
            } else {
                h = w / targetRatio
            }
        }
        let z = max(1.0, zoom)
        let cw = Self.even(w / z, maxVal: width)
        let ch = Self.even(h / z, maxVal: height)
        let x = (width - cw) / 2
        let y = (height - ch) / 2
        return CGRect(x: x, y: y, width: cw, height: ch)
    }

    private static func even(_ v: Double, maxVal: Int) -> Int {
        let rounded = Int(v.rounded()) / 2 * 2
        let upper = max(2, maxVal - (maxVal % 2))
        return min(max(2, rounded), upper)
    }
}

/// 照片与视频原生硬解/硬编裁剪导出器（始终另存为 `<原名>_<suffix>.jpg|.mp4`，绝不覆写原件）
public enum MediaCropper {
    public enum Error: Swift.Error, LocalizedError {
        case nothingToCrop
        case decodeFailed
        case exportFailed(String)

        public var errorDescription: String? {
            switch self {
            case .nothingToCrop: return L("当前为 1x 原比例，无需裁剪", "Nothing to crop (1x original)")
            case .decodeFailed: return L("无法解码源媒体文件", "Failed to decode source media")
            case .exportFailed(let msg): return L("裁剪导出失败：\(msg)", "Crop export failed: \(msg)")
            }
        }
    }

    public static func outputURL(for sourceURL: URL, spec: CropSpec, isVideo: Bool) -> URL {
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let srcExt = sourceURL.pathExtension.lowercased()
        let outExt = isVideo ? "mp4" : "jpg"
        // 若源扩展名与输出扩展名不同（例如 IMG_1.heic 与 IMG_1.jpg），保留源格式标记避免互盖
        let extTag = (srcExt.isEmpty || srcExt == outExt) ? "" : "_\(srcExt)"
        return sourceURL.deletingLastPathComponent().appendingPathComponent("\(base)\(extTag)_\(spec.suffix).\(outExt)")
    }

    /// 裁剪照片并导出为 95% JPEG（自动按 EXIF 方向旋转为正像后再居中裁剪）
    public static func cropPhoto(sourceURL: URL, spec: CropSpec) async throws -> URL {
        guard !spec.isNone else { throw Error.nothingToCrop }
        return try await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
                throw Error.decodeFailed
            }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw Error.decodeFailed
            }
            let cropRect = spec.rect(width: image.width, height: image.height)
            guard let cropped = image.cropping(to: cropRect) else {
                throw Error.exportFailed("CGImage cropping returned nil")
            }
            let destURL = outputURL(for: sourceURL, spec: spec, isVideo: false)
            let tmpURL = destURL.deletingLastPathComponent().appendingPathComponent(".crop_\(UUID().uuidString)_\(destURL.lastPathComponent)")
            guard let dest = CGImageDestinationCreateWithURL(tmpURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw Error.exportFailed("CGImageDestination init failed")
            }
            var dstProps: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
            if let srcProps = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                if let exif = srcProps[kCGImagePropertyExifDictionary] { dstProps[kCGImagePropertyExifDictionary] = exif }
                if let gps = srcProps[kCGImagePropertyGPSDictionary] { dstProps[kCGImagePropertyGPSDictionary] = gps }
            }
            CGImageDestinationAddImage(dest, cropped, dstProps as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                try? FileManager.default.removeItem(at: tmpURL)
                throw Error.exportFailed("CGImageDestination finalize failed")
            }
            if FileManager.default.fileExists(atPath: destURL.path) {
                try? FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tmpURL, to: destURL)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path),
               let modDate = attrs[.modificationDate] as? Date {
                try? FileManager.default.setAttributes([.modificationDate: modDate], ofItemAtPath: destURL.path)
            }
            return destURL
        }.value
    }

    /// 裁剪视频并保留音轨，导出为 H.264 MP4
    public static func cropVideo(sourceURL: URL, spec: CropSpec) async throws -> URL {
        guard !spec.isNone else { throw Error.nothingToCrop }
        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = videoTracks.first else { throw Error.decodeFailed }
        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        let duration = try await asset.load(.duration)
        let nominalFps = try await track.load(.nominalFrameRate)
        let targetFps = max(15, min(120, Int32(nominalFps > 1 ? nominalFps.rounded() : 30)))

        let transformedBounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let orientedW = max(2, Int(abs(transformedBounds.width).rounded()))
        let orientedH = max(2, Int(abs(transformedBounds.height).rounded()))
        let cropRect = spec.rect(width: orientedW, height: orientedH)

        // 先把 preferredTransform 归一化到 (0,0) 原点，再平移裁切窗口
        let normalizeTx = CGAffineTransform(translationX: -transformedBounds.minX, y: -transformedBounds.minY)
        let cropTx = CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY)
        let finalTransform = preferredTransform.concatenating(normalizeTx).concatenating(cropTx)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layerInst = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layerInst.setTransform(finalTransform, at: .zero)
        instruction.layerInstructions = [layerInst]

        let videoComp = AVMutableVideoComposition()
        videoComp.renderSize = cropRect.size
        videoComp.frameDuration = CMTime(value: 1, timescale: targetFps)
        videoComp.instructions = [instruction]

        let destURL = outputURL(for: sourceURL, spec: spec, isVideo: true)
        let tmpURL = destURL.deletingLastPathComponent().appendingPathComponent(".crop_\(UUID().uuidString)_\(destURL.lastPathComponent)")
        try? FileManager.default.removeItem(at: tmpURL)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw Error.exportFailed("AVAssetExportSession unavailable")
        }
        exporter.outputURL = tmpURL
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComp
        exporter.shouldOptimizeForNetworkUse = true

        await exporter.export()
        if exporter.status == .completed {
            if FileManager.default.fileExists(atPath: destURL.path) {
                try? FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tmpURL, to: destURL)
            return destURL
        }
        try? FileManager.default.removeItem(at: tmpURL)
        throw Error.exportFailed(exporter.error?.localizedDescription ?? "status=\(exporter.status.rawValue)")
    }
}

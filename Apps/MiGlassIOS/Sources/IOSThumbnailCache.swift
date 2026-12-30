import AVFoundation
import AVKit
import ImageIO
import Photos
import SwiftUI
import UIKit
import XiaoLinkCore

/// 系统相册保存工具（统一供相册页与设备页最近照片查看器调用）
enum IOSPhotoLibrarySaver {
    static func save(_ item: LocalMediaItem, completion: @escaping @MainActor (Bool, String) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                let msg = L("未授予系统相册写入权限", "Photos add permission denied")
                Task { @MainActor in completion(false, msg) }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                if item.kind == .video {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: item.url)
                } else if item.kind == .photo {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: item.url)
                }
            }) { ok, err in
                let msg = ok
                    ? L("已保存到 iPhone 系统相册：\(item.fileName)", "Saved to Photos: \(item.fileName)")
                    : L("保存失败：\(err?.localizedDescription ?? "unknown")", "Save failed: \(err?.localizedDescription ?? "unknown")")
                Task { @MainActor in completion(ok, msg) }
            }
        }
    }
}

/// 高性能异步本地照片/视频缩略图缓存：
/// - 设 32 MB 内存字节上限，防止长相册内存膨胀
/// - 缓存键包含文件大小与修改时间，同名文件更新后即时刷新
/// - 支持协作取消，滚出屏幕的解码任务及时退出
final class IOSThumbnailCache: @unchecked Sendable {
    static let shared = IOSThumbnailCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 200
        c.totalCostLimit = 32 * 1024 * 1024 // 32 MB 上限
        return c
    }()

    func cachedImage(for item: LocalMediaItem, pixelSize: Int) -> UIImage? {
        cache.object(forKey: key(item, pixelSize))
    }

    func loadThumbnail(for item: LocalMediaItem, pixelSize: Int = 360) async -> UIImage? {
        let k = key(item, pixelSize)
        if let hit = cache.object(forKey: k) {
            return hit
        }
        guard !Task.isCancelled else { return nil }
        let decodeTask = Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard !Task.isCancelled else { return nil }
            switch item.kind {
            case .photo:
                return Self.decodePhotoThumbnail(url: item.url, maxPixelSize: pixelSize)
            case .video:
                return Self.decodeVideoThumbnail(url: item.url, maxPixelSize: pixelSize)
            case .audio:
                return nil
            }
        }
        let img = await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
        guard !Task.isCancelled, let img else { return nil }
        let cost = Self.imageCostBytes(img)
        cache.setObject(img, forKey: k, cost: cost)
        return img
    }

    private func key(_ item: LocalMediaItem, _ pixelSize: Int) -> NSString {
        let mtime = Int64(item.createdAt.timeIntervalSince1970)
        return "\(item.url.path)#\(item.fileSize)#\(mtime)#\(pixelSize)" as NSString
    }

    private static func imageCostBytes(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let pxW = Int(image.size.width * image.scale)
        let pxH = Int(image.size.height * image.scale)
        return max(1, pxW * pxH * 4)
    }

    private static func decodePhotoThumbnail(url: URL, maxPixelSize: Int) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            return UIImage(contentsOfFile: url.path)
        }
        return UIImage(cgImage: cg)
    }

    private static func decodeVideoThumbnail(url: URL, maxPixelSize: Int) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let time = CMTime(seconds: 0.2, preferredTimescale: 600)
        if let cg = try? gen.copyCGImage(at: time, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        if !Task.isCancelled, let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        return nil
    }
}

/// 照片/视频视觉缩略图卡片：直接显示真实画面、蓝牙快拍 BT 徽章与视频角标
struct IOSMediaThumbnailView: View {
    let item: LocalMediaItem
    var pixelSize: Int = 360
    var cornerRadius: CGFloat = 10

    @State private var image: UIImage? = nil

    private var isBluetoothSnap: Bool {
        item.fileName.hasPrefix("BT_")
    }

    private var taskIdentity: String {
        "\(item.url.path)#\(item.fileSize)#\(Int64(item.createdAt.timeIntervalSince1970))"
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(.secondarySystemFill)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Image(systemName: item.kind == .video ? "video.fill" : "photo")
                        .font(.title3)
                        .foregroundStyle(.secondary.opacity(0.6))
                }
            }
            .overlay(alignment: .topLeading) {
                if isBluetoothSnap {
                    Text("BT")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.62), in: Capsule())
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.kind == .video {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text(L("视频", "VID"))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.62), in: Capsule())
                    .padding(5)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .aspectRatio(1, contentMode: .fit)
        .task(id: taskIdentity) {
            if let cached = IOSThumbnailCache.shared.cachedImage(for: item, pixelSize: pixelSize) {
                image = cached
                return
            }
            image = await IOSThumbnailCache.shared.loadThumbnail(for: item, pixelSize: pixelSize)
        }
    }
}

/// 共享的媒体大图查看/播放/裁剪/导出弹窗（相册页与设备页最近照片共用，确保视频与照片均正常展示）
struct IOSMediaViewerSheet: View {
    @Bindable var model: GlassesAppModel
    let item: LocalMediaItem
    var onSaveResult: ((Bool, String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: Double = 1.0
    @State private var aspect: CropSpec.Aspect = .original
    @State private var isCropping = false
    @State private var message = ""
    @State private var messageFailed = false
    @State private var player: AVPlayer? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                ZStack {
                    Color.black
                    if item.kind == .video {
                        if let player {
                            VideoPlayer(player: player)
                        }
                    } else if let img = UIImage(contentsOfFile: item.url.path) {
                        Image(uiImage: img).resizable().scaledToFit()
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform").font(.largeTitle).foregroundStyle(.white)
                            Text(item.fileName).font(.caption.monospaced()).foregroundStyle(.white.opacity(0.8))
                        }
                    }
                }
                .frame(maxHeight: 380)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .onAppear {
                    if item.kind == .video { player = AVPlayer(url: item.url) }
                }
                .onDisappear {
                    player?.pause()
                    player = nil
                }

                if item.kind != .audio {
                    Picker(L("变焦", "Zoom"), selection: $zoom) {
                        ForEach(CropSpec.zooms, id: \.self) { z in
                            Text(CropSpec.zoomLabel(z)).tag(z)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker(L("画幅", "Aspect"), selection: $aspect) {
                        ForEach(CropSpec.Aspect.allCases) { a in
                            Text(a.label).tag(a)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        Button(isCropping ? L("裁剪中…", "Cropping…") : L("另存裁剪副本", "Save Crop")) {
                            isCropping = true
                            let spec = CropSpec(zoom: zoom, aspect: aspect)
                            Task {
                                do {
                                    let url = try await model.cropLocalMedia(item, spec: spec)
                                    messageFailed = false
                                    message = L("已生成：\(url.lastPathComponent)", "Saved: \(url.lastPathComponent)")
                                } catch {
                                    messageFailed = true
                                    message = error.localizedDescription
                                }
                                isCropping = false
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isCropping || CropSpec(zoom: zoom, aspect: aspect).isNone)

                        Button(L("存到系统相册", "Save to Photos")) {
                            IOSPhotoLibrarySaver.save(item) { ok, msg in
                                messageFailed = !ok
                                message = msg
                                onSaveResult?(ok, msg)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                ShareLink(item: item.url) {
                    Label(L("分享 / 导出文件", "Share / Export File"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)

                if !message.isEmpty {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(messageFailed ? .red : .green)
                }
                Spacer()
            }
            .padding()
            .navigationTitle(item.fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("完成", "Done")) { dismiss() }
                }
            }
        }
    }
}

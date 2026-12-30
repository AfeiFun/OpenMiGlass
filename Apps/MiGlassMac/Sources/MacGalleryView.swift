import AppKit
import AVFoundation
import AVKit
import SwiftUI
import XiaoLinkCore

struct MacGalleryView: View {
    @Bindable var model: GlassesAppModel
    @State private var filter: MediaFilter = .all
    @State private var selectedItem: LocalMediaItem? = nil

    enum MediaFilter: String, CaseIterable, Identifiable {
        case all, photo, video, audio
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: return L("全部", "All")
            case .photo: return L("照片", "Photos")
            case .video: return L("视频", "Videos")
            case .audio: return L("录音", "Recordings")
            }
        }
    }

    private var filteredLocalMedia: [LocalMediaItem] {
        switch filter {
        case .all: return model.localMedia
        case .photo: return model.localMedia.filter { $0.kind == .photo }
        case .video: return model.localMedia.filter { $0.kind == .video }
        case .audio: return model.localMedia.filter { $0.kind == .audio }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                syncControlCard
                if !model.glassesMedia.isEmpty {
                    glassesThumbnailsCard
                }
                localGalleryCard
            }
            .padding(20)
        }
        .navigationTitle(L("相册与同步", "Gallery & Sync"))
        .onAppear {
            model.refreshLocalMedia()
            if model.isConnected && model.glassesMedia.isEmpty {
                model.requestGlassesMediaList()
            }
        }
        .sheet(item: $selectedItem) { item in
            MacMediaViewerSheet(model: model, item: item)
        }
    }

    private var syncControlCard: some View {
        MacSurfaceCard(padding: 18) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(LinearGradient(colors: [.blue.opacity(0.18), .indigo.opacity(0.14)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 52, height: 52)
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(.blue)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("眼镜照片、视频与录音同步", "Sync Photos, Videos & Recordings"))
                            .font(.headline)
                        let photos = model.localMedia.filter { $0.kind == .photo }.count
                        let videos = model.localMedia.filter { $0.kind == .video }.count
                        let audios = model.localMedia.filter { $0.kind == .audio }.count
                        HStack(spacing: 6) {
                            MacStatusPill(text: L("\(photos) 照片", "\(photos) Photos"), systemImage: "photo", tint: .blue)
                            MacStatusPill(text: L("\(videos) 视频", "\(videos) Videos"), systemImage: "video", tint: .purple)
                            MacStatusPill(text: L("\(audios) 录音", "\(audios) Audio"), systemImage: "waveform", tint: .orange)
                            Text(L("不删眼镜原件", "Originals kept"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Button {
                        model.quickSnapOverBluetooth()
                    } label: {
                        Label(
                            model.isBluetoothSnapping ? L("快拍中…", "Snapping…") : L("蓝牙快拍", "BT Snap"),
                            systemImage: "camera.viewfinder"
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(!model.isConnected || model.isBluetoothSnapping || model.isSyncingMedia)
                    .help(L("不切 Wi-Fi、不断网，3–5 秒通过蓝牙直拍一张 960×720 照片存到本地相册",
                            "Snap a 960×720 photo over Bluetooth in 3–5s without switching Wi-Fi"))

                    Button {
                        NSWorkspace.shared.open(model.mediaDirectoryURL)
                    } label: {
                        Label(L("访达", "Finder"), systemImage: "folder")
                    }
                    .buttonStyle(.bordered)

                    if model.isSyncingMedia {
                        Button(L("取消同步", "Cancel"), role: .destructive) {
                            model.cancelMediaSync()
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button {
                            model.syncMediaFromGlasses()
                        } label: {
                            Label(L("一键同步到本地", "Sync to Mac"), systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.isConnected || model.isBluetoothSnapping)
                    }
                }

                if model.isSyncingMedia {
                    ProgressView(value: model.mediaSyncProgress)
                        .progressViewStyle(.linear)
                }
                if !model.bluetoothSnapStatus.isEmpty {
                    HStack(spacing: 10) {
                        if model.isBluetoothSnapping {
                            ProgressView().controlSize(.small)
                        }
                        Text(model.bluetoothSnapStatus)
                            .font(.caption)
                            .foregroundStyle(model.bluetoothSnapFailed ? .red : .green)
                        Spacer()
                        if let snap = model.lastBluetoothSnapItem, !model.isBluetoothSnapping && !model.bluetoothSnapFailed {
                            Button(L("查看大图", "View Photo")) {
                                selectedItem = snap
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                if !model.mediaSyncStatus.isEmpty {
                    Text(model.mediaSyncStatus)
                        .font(.caption)
                        .foregroundStyle(model.mediaSyncFailed ? .red : .secondary)
                }
                Text(L("「蓝牙快拍」全程不断网（960×720）；「一键同步到本地」拉取 1200 万原片与视频，会临时切到眼镜热点并短暂断网，完成后自动恢复。",
                       "BT Snap stays online (960×720); Sync to Mac pulls full-res 12MP originals & videos via the glasses hotspot and reconnects automatically."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var glassesThumbnailsCard: some View {
        MacSurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                MacCardHeader(
                    icon: "sparkles.rectangle.stack",
                    iconColor: .teal,
                    title: L("眼镜端最近拍摄", "Recent on Glasses"),
                    subtitle: L("蓝牙低功耗缩略图预览 · \(model.glassesMedia.count) 项", "Bluetooth thumbnails · \(model.glassesMedia.count) item(s)")
                ) {
                    HStack(spacing: 8) {
                        if let dl = model.downloadingThumbnailId {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.small)
                                Text(dl).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        Button(L("刷新列表", "Refresh")) { model.requestGlassesMediaList() }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(!model.isConnected)
                        Button(L("拉取缩略图", "Fetch Thumbs")) { model.downloadThumbnails() }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(!model.isConnected)
                    }
                }

                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(model.glassesMedia, id: \.id) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(MacTheme.subtleFill)
                                    if let thumbURL = model.thumbnailURL(for: item.id),
                                       let nsImg = NSImage(contentsOf: thumbURL) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 124, height: 92)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    } else {
                                        Image(systemName: item.id.hasPrefix("VID") ? "video" : "photo")
                                            .font(.title2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(width: 124, height: 92)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(MacTheme.hairline, lineWidth: 0.75)
                                )

                                Text(item.id)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                    .frame(width: 124, alignment: .leading)
                            }
                        }
                    }
                    .id(model.thumbnailRevision)
                }
            }
        }
    }

    private var localGalleryCard: some View {
        MacSurfaceCard(padding: 18) {
            VStack(alignment: .leading, spacing: 14) {
                MacCardHeader(
                    icon: "square.grid.2x2.fill",
                    iconColor: .accentColor,
                    title: L("本地已同步媒体", "Synced Local Media"),
                    subtitle: model.mediaDirectoryURL.path
                ) {
                    HStack(spacing: 8) {
                        Picker("", selection: $filter) {
                            ForEach(MediaFilter.allCases) { f in
                                Text(f.label).tag(f)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 260)

                        Button {
                            model.refreshLocalMedia()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if filteredLocalMedia.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.stack")
                            .font(.system(size: 36))
                            .foregroundStyle(.tertiary)
                        Text(L("暂无已同步的媒体文件", "No Synced Media Yet"))
                            .font(.headline)
                        Text(L("连接眼镜后点击右上角「一键同步到本地」，即可将眼镜拍摄的照片、视频与录音无损保存到 Mac。",
                               "Connect your glasses and click Sync to Mac to save photos, videos, and recordings locally."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .frame(maxWidth: .infinity, minHeight: 260)
                } else if filter == .audio {
                    VStack(spacing: 8) {
                        ForEach(filteredLocalMedia) { item in
                            audioRow(item)
                        }
                    }
                } else {
                    let columns = [GridItem(.adaptive(minimum: 175, maximum: 220), spacing: 14)]
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(filteredLocalMedia) { item in
                            if item.kind == .audio {
                                audioTile(item)
                            } else {
                                mediaTile(item)
                            }
                        }
                    }
                }
            }
        }
    }

    private func mediaTile(_ item: LocalMediaItem) -> some View {
        Button {
            selectedItem = item
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottomLeading) {
                    LocalMediaThumbView(item: item)
                        .frame(height: 130)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    if item.kind == .video {
                        Label(L("视频", "Video"), systemImage: "play.circle.fill")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(6)
                    }
                }
                Text(item.fileName)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func audioTile(_ item: LocalMediaItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.accentColor.opacity(0.1))
                Image(systemName: "waveform")
                    .font(.system(size: 32))
                    .foregroundStyle(.tint)
            }
            .frame(height: 130)
            Text(item.fileName).font(.caption.monospaced()).lineLimit(1)
            HStack {
                Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button(L("打开", "Open")) { NSWorkspace.shared.open(item.url) }
                    .buttonStyle(.bordered).controlSize(.mini)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
    }

    private func audioRow(_ item: LocalMediaItem) -> some View {
        HStack {
            Image(systemName: "waveform.circle.fill")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName).font(.body.monospaced())
                Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("播放 / 打开", "Open")) { NSWorkspace.shared.open(item.url) }
                .buttonStyle(.bordered)
            Button(L("访达显示", "Reveal")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                .buttonStyle(.bordered)
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct LocalMediaThumbView: View {
    let item: LocalMediaItem
    @State private var thumb: NSImage? = nil

    var body: some View {
        ZStack {
            Color.primary.opacity(0.06)
            if let thumb {
                Image(nsImage: thumb)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: item.kind == .video ? "film" : "photo")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: item.url) {
            let url = item.url
            if item.kind == .photo {
                let cg = await Task.detached { () -> CGImage? in
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 480,
                    ]
                    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                }.value
                if let cg {
                    thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            } else if item.kind == .video {
                let cg = await Task.detached { () -> CGImage? in
                    let asset = AVURLAsset(url: url)
                    let gen = AVAssetImageGenerator(asset: asset)
                    gen.appliesPreferredTrackTransform = true
                    gen.maximumSize = CGSize(width: 480, height: 480)
                    return try? gen.copyCGImage(at: .zero, actualTime: nil)
                }.value
                if let cg {
                    thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }
        }
    }
}

private struct MacMediaViewerSheet: View {
    @Bindable var model: GlassesAppModel
    let item: LocalMediaItem
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: Double = 1.0
    @State private var aspect: CropSpec.Aspect = .original
    @State private var isCropping = false
    @State private var cropMessage = ""
    @State private var player: AVPlayer? = nil
    @State private var previewImage: NSImage? = nil

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.fileName).font(.headline.monospaced())
                    Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("在访达中显示", "Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                }
                .buttonStyle(.bordered)
                Button(L("用默认应用打开", "Open Externally")) {
                    NSWorkspace.shared.open(item.url)
                }
                .buttonStyle(.bordered)
                Button(L("关闭", "Close")) { dismiss() }
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color.black)
                if item.kind == .video {
                    if let player {
                        VideoPlayer(player: player)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                } else if let previewImage {
                    Image(nsImage: previewImage)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
            .frame(minHeight: 380, maxHeight: 480)
            .onAppear {
                if item.kind == .video {
                    player = AVPlayer(url: item.url)
                }
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
            .task(id: item.url) {
                guard item.kind == .photo else { return }
                let url = item.url
                let cg = await Task.detached { () -> CGImage? in
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1600,
                    ]
                    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                }.value
                if let cg {
                    previewImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }

            // 变焦与画幅裁剪控制条（不修改原件，另存裁剪副本）
            HStack(spacing: 12) {
                Text(L("变焦", "Zoom")).font(.caption.bold())
                Picker("", selection: $zoom) {
                    ForEach(CropSpec.zooms, id: \.self) { z in
                        Text(CropSpec.zoomLabel(z)).tag(z)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 220)

                Text(L("画幅", "Aspect")).font(.caption.bold())
                Picker("", selection: $aspect) {
                    ForEach(CropSpec.Aspect.allCases) { a in
                        Text(a.label).tag(a)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 240)

                Spacer()

                Button(isCropping ? L("裁剪中…", "Cropping…") : L("另存裁剪副本", "Save Cropped Copy")) {
                    runCrop()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isCropping || CropSpec(zoom: zoom, aspect: aspect).isNone)
            }

            if !cropMessage.isEmpty {
                Text(cropMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(minWidth: 780, minHeight: 580)
    }

    private func runCrop() {
        isCropping = true
        cropMessage = ""
        let spec = CropSpec(zoom: zoom, aspect: aspect)
        Task {
            do {
                let out = try await model.cropLocalMedia(item, spec: spec)
                cropMessage = L("已保存裁剪副本：\(out.lastPathComponent)", "Saved cropped copy: \(out.lastPathComponent)")
            } catch {
                cropMessage = L("裁剪失败：\(error.localizedDescription)", "Crop failed: \(error.localizedDescription)")
            }
            isCropping = false
        }
    }
}

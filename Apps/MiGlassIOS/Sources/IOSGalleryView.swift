import AVKit
import Photos
import SwiftUI
import UIKit
import XiaoLinkCore

struct IOSGalleryView: View {
    private enum MediaFilter: String, CaseIterable, Identifiable {
        case all
        case btSnap
        case hdPhoto
        case video

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L("全部", "All")
            case .btSnap: return L("蓝牙快拍", "BT Snap")
            case .hdPhoto: return L("高清原图", "HD Photo")
            case .video: return L("视频", "Video")
            }
        }
    }

    @Bindable var model: GlassesAppModel
    @State private var selectedItem: LocalMediaItem? = nil
    @State private var filter: MediaFilter = .all
    @State private var saveToast = ""
    @State private var saveToastFailed = false

    private var visualMedia: [LocalMediaItem] {
        let base = model.localMedia.filter { $0.kind != .audio }
        switch filter {
        case .all:
            return base
        case .btSnap:
            return base.filter { $0.kind == .photo && $0.fileName.hasPrefix("BT_") }
        case .hdPhoto:
            return base.filter { $0.kind == .photo && !$0.fileName.hasPrefix("BT_") }
        case .video:
            return base.filter { $0.kind == .video }
        }
    }

    private var audioMedia: [LocalMediaItem] {
        model.localMedia.filter { $0.kind == .audio }
    }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // 顶部紧凑操作栏：直接一键快拍或同步，不挤占照片墙首屏
                    actionHeaderCard

                    // 眼镜端新媒体蓝牙缩略图条（如有）
                    if !model.glassesMedia.isEmpty {
                        glassesThumbnailsStrip
                    }

                    // 照片与视频视觉网格（直接展示真实缩略图画面）
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            let photos = model.localMedia.filter { $0.kind == .photo }.count
                            let videos = model.localMedia.filter { $0.kind == .video }.count
                            Text(L("照片与视频（\(photos) 照片 · \(videos) 视频）", "Photos & Videos (\(photos) · \(videos))"))
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                        .padding(.horizontal, 16)

                        Picker(L("筛选", "Filter"), selection: $filter) {
                            ForEach(MediaFilter.allCases) { f in
                                Text(f.title).tag(f)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)

                        if visualMedia.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "photo.on.rectangle.angled")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary.opacity(0.6))
                                Text(L("当前分类下还没有照片或视频", "No photos or videos in this filter"))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                        } else {
                            LazyVGrid(columns: gridColumns, spacing: 4) {
                                ForEach(visualMedia) { item in
                                    Button {
                                        selectedItem = item
                                    } label: {
                                        IOSMediaThumbnailView(item: item, pixelSize: 380, cornerRadius: 8)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button {
                                            saveToPhotos(item)
                                        } label: {
                                            Label(L("保存到系统相册", "Save to Photos"), systemImage: "square.and.arrow.down")
                                        }
                                        ShareLink(item: item.url) {
                                            Label(L("分享 / 导出", "Share / Export"), systemImage: "square.and.arrow.up")
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                        }
                    }

                    // 录音独立列表区（如有）
                    if !audioMedia.isEmpty {
                        audioSection
                    }
                }
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(L("相册与同步", "Gallery"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.refreshLocalMedia()
                        if model.isConnected { model.requestGlassesMediaList() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .onAppear {
                model.refreshLocalMedia()
            }
            .sheet(item: $selectedItem) { item in
                IOSMediaViewerSheet(model: model, item: item) { ok, msg in
                    saveToastFailed = !ok
                    saveToast = msg
                }
            }
        }
    }

    private var actionHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.isSyncingMedia {
                HStack {
                    ProgressView(value: model.mediaSyncProgress)
                    Button(L("取消同步", "Cancel Sync"), role: .destructive) {
                        model.cancelMediaSync()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        model.quickSnapOverBluetooth()
                    } label: {
                        Label(
                            model.isBluetoothSnapping ? L("快拍中…", "Snapping…") : L("蓝牙快拍", "BT Snap"),
                            systemImage: "camera.viewfinder"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isConnected || model.isBluetoothSnapping)

                    Button {
                        model.syncMediaFromGlasses()
                    } label: {
                        Label(L("一键同步到本地", "Sync from Glasses"), systemImage: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!model.isConnected || model.isBluetoothSnapping || model.aiPhotoBusy || model.aiPhase != .idle || model.videoChat.isActive || model.translate.isActive || model.isCustomStreaming)
                }
            }

            if !model.bluetoothSnapStatus.isEmpty {
                HStack(spacing: 8) {
                    if model.isBluetoothSnapping { ProgressView().controlSize(.small) }
                    Text(model.bluetoothSnapStatus)
                        .font(.caption)
                        .foregroundStyle(model.bluetoothSnapFailed ? .red : .green)
                    Spacer()
                    if let snap = model.lastBluetoothSnapItem, !model.isBluetoothSnapping && !model.bluetoothSnapFailed {
                        Button(L("查看", "View")) { selectedItem = snap }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
            }
            if !model.mediaSyncStatus.isEmpty {
                Text(model.mediaSyncStatus)
                    .font(.caption)
                    .foregroundStyle(model.mediaSyncFailed ? .red : .secondary)
            }
            if !saveToast.isEmpty {
                Text(saveToast)
                    .font(.caption)
                    .foregroundStyle(saveToastFailed ? .red : .green)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }

    private var glassesThumbnailsStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("眼镜端新媒体（\(model.glassesMedia.count)）", "Recent on Glasses (\(model.glassesMedia.count))"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("拉取缩略图", "Fetch Thumbs")) {
                    model.downloadThumbnails()
                }
                .font(.caption)
                .disabled(!model.isConnected)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.glassesMedia, id: \.id) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            if let url = model.thumbnailURL(for: item.id),
                               let uiImg = UIImage(contentsOfFile: url.path) {
                                Image(uiImage: uiImg)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 88, height: 66)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            } else {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.secondary.opacity(0.15))
                                    .frame(width: 88, height: 66)
                                    .overlay(Image(systemName: item.id.hasPrefix("VID") ? "video" : "photo").foregroundStyle(.secondary))
                            }
                            Text(item.id)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 88, alignment: .leading)
                        }
                    }
                }
                .id(model.thumbnailRevision)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
    }

    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("眼镜录音（\(audioMedia.count)）", "Recordings (\(audioMedia.count))"))
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)

            VStack(spacing: 0) {
                ForEach(Array(audioMedia.enumerated()), id: \.element.id) { idx, item in
                    Button {
                        selectedItem = item
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "waveform")
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.fileName).font(.subheadline.monospaced()).lineLimit(1)
                                Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    if idx + 1 < audioMedia.count {
                        Divider().padding(.leading, 40)
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 16)
        }
    }

    private func saveToPhotos(_ item: LocalMediaItem) {
        IOSPhotoLibrarySaver.save(item) { ok, msg in
            saveToastFailed = !ok
            saveToast = msg
        }
    }
}

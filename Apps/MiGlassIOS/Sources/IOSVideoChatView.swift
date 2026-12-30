import SwiftUI
import UIKit
import XiaoLinkCore

/// 独立帧画布子视图：仅在预览帧更新时重绘，避免 20 fps 视频帧触发整页 SwiftUI body 重算
private struct IOSPreviewImageCanvas: View {
    let previewState: VideoPreviewState
    let isActive: Bool

    var body: some View {
        if let cg = previewState.image {
            Image(decorative: cg, scale: 1.0)
                .resizable()
                .scaledToFit()
        } else {
            VStack(spacing: 8) {
                Image(systemName: "video.slash").font(.title).foregroundStyle(.white.opacity(0.6))
                Text(isActive
                     ? L("本机 :1935 等待眼镜推流…", "Listening on :1935 for glasses stream…")
                     : L("戴好眼镜并点击「开始」", "Wear glasses and tap Start"))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }
}

struct IOSVideoChatView: View {
    @Bindable var model: GlassesAppModel
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    @State private var audioMode: IOSAudioRoute.Mode = .speaker
    @State private var audioWarning: String? = nil
    @State private var selectedPreviewOnly = false
    @State private var fullScreenPreview = false
    @State private var showFullScreenChrome = true
    @State private var showWifiSheet = false
    @State private var showCustomRtmpSheet = false
    @State private var customResolution = 2
    @State private var customFps = 30
    @State private var draftMessage = ""
    @State private var wasBackgrounded = false

    private var effectivePreviewOnly: Bool {
        model.videoChat.isActive ? model.videoChat.previewOnly : selectedPreviewOnly
    }

    var body: some View {
        NavigationStack {
            Group {
                if verticalSizeClass == .compact {
                    // 横屏左右分栏，避免画面与聊天区互相挤压
                    HStack(spacing: 0) {
                        videoHeader
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(8)
                        Divider()
                        VStack(spacing: 0) {
                            preStartControls
                            errorBanners
                            transcriptArea
                            Divider()
                            bottomActionBar
                        }
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        videoHeader
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .padding(.horizontal, 14)
                            .padding(.top, 8)
                        preStartControls
                        errorBanners
                        transcriptArea
                        Divider()
                        bottomActionBar
                    }
                }
            }
            .navigationTitle(L("实时视频对话", "Video Chat"))
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                model.refreshLocalIps()
                if model.videoChat.isActive {
                    selectedPreviewOnly = model.videoChat.previewOnly
                }
                UIApplication.shared.isIdleTimerDisabled = model.videoChat.isActive
            }
            .task(id: model.selectedLocalIp.isEmpty) {
                // 刚从眼镜热点同步切回 Wi-Fi 时自动轮询 15 秒刷新局域网 IP，免去手动点「刷新 IP」
                guard model.selectedLocalIp.isEmpty else { return }
                for _ in 0..<8 {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    model.refreshLocalIps()
                    if !model.selectedLocalIp.isEmpty { break }
                }
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .onChange(of: model.videoChat.isActive) { _, active in
                UIApplication.shared.isIdleTimerDisabled = active
                if !active {
                    audioWarning = nil
                    if !model.videoChat.previewOnly {
                        IOSAudioRoute.deactivate()
                    }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    wasBackgrounded = true
                    model.notifyVideoChatEnteredBackground()
                } else if phase == .active && wasBackgrounded {
                    wasBackgrounded = false
                    if model.videoChat.isActive {
                        // 仅当真正进入过后台再返回前台时，才检查并恢复本地 RTMP 监听（避免下拉控制中心误触发）
                        model.resumeVideoChatAfterForeground()
                    }
                }
            }
            .sheet(isPresented: $showWifiSheet) {
                wifiSheet
            }
            .sheet(isPresented: $showCustomRtmpSheet) {
                customRtmpSheet
            }
            .fullScreenCover(isPresented: $fullScreenPreview) {
                fullScreenOverlay
            }
        }
    }

    private var videoHeader: some View {
        ZStack {
            Color.black
            IOSPreviewImageCanvas(previewState: model.previewState, isActive: model.videoChat.isActive)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(alignment: .topLeading) {
            if model.videoChat.isActive {
                let isPreview = model.videoChat.previewOnly && model.videoChat.phase == .live
                Text(isPreview ? L("预览中", "Preview") : model.videoChat.phase.localizedTitle)
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(model.videoChat.phase == .live ? (isPreview ? Color.green : Color.red) : Color.orange, in: Capsule())
                    .padding(10)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                showFullScreenChrome = true
                fullScreenPreview = true
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(.black.opacity(0.55), in: Circle())
            }
            .padding(10)
        }
    }

    @ViewBuilder
    private var preStartControls: some View {
        if !model.videoChat.isActive {
            VStack(spacing: 10) {
                Picker(L("模式", "Mode"), selection: $selectedPreviewOnly) {
                    Text(L("Gemini Live 对话", "Gemini Live")).tag(false)
                    Text(L("仅画面预览", "Preview Only")).tag(true)
                }
                .pickerStyle(.segmented)

                if !selectedPreviewOnly {
                    HStack {
                        Picker(L("音频输出", "Audio Output"), selection: $audioMode) {
                            ForEach(IOSAudioRoute.Mode.allCases) { m in
                                Text(m.localizedTitle).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        AudioRoutePickerButton()
                            .frame(width: 34, height: 34)
                    }
                }

                HStack {
                    Menu {
                        ForEach(model.localIps) { item in
                            Button(item.label) { model.selectedLocalIp = item.ip }
                        }
                    } label: {
                        Label(
                            model.selectedLocalIp.isEmpty
                                ? L("无局域网/热点 IP", "No LAN / Hotspot IP")
                                : L("接收 IP：\(model.selectedLocalIp)", "IP: \(model.selectedLocalIp)"),
                            systemImage: "network"
                        )
                        .font(.caption)
                    }
                    Spacer()
                    Button(L("刷新 IP", "Refresh IP")) { model.refreshLocalIps() }.font(.caption)
                    Button(L("自定义推流", "RTMP")) { showCustomRtmpSheet = true }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .tint(model.isCustomStreaming ? .red : .secondary)
                    Button(L("眼镜 Wi-Fi", "Wi-Fi")) { showWifiSheet = true }.font(.caption).buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
        }
    }

    @ViewBuilder
    private var errorBanners: some View {
        if let warn = audioWarning {
            Text(warn)
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
        if let err = model.videoChat.error {
            Text(err)
                .font(.caption)
                .foregroundStyle(.red)
                .padding(.horizontal, 14)
                .padding(.top, 6)
        }
    }

    private var transcriptArea: some View {
        ScrollViewReader { proxy in
            let lines = model.videoChat.lines + (model.videoChat.current.map { [$0] } ?? [])
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if lines.isEmpty {
                        Text(effectivePreviewOnly
                             ? L("仅画面预览模式（路线 B）：不会占用系统音频，适合配合官方 Gemini App 屏幕共享。请先在官方 Gemini App 开启 Live 屏幕共享，再切回本 App 并点右上角全屏预览。",
                                 "Preview Only mode (Route B) does not claim audio, ideal for official Gemini App Live screen sharing. Start screen share in Gemini first, then return here and go full screen.")
                             : L("提示：O95 推 RTMP 时固件会静音眼镜扬声器，回复默认走 iPhone 扬声器；佩戴 AirPods 时点击下方音频路由按钮切换。户外无 Wi-Fi 可开 iPhone 个人热点并下发热点名给眼镜。",
                                 "Tip: O95 firmware mutes glasses speakers during RTMP. Audio replies play on iPhone speaker by default, or tap the audio route button for AirPods. Outdoors, connect glasses to your iPhone Personal Hotspot."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 16)
                    } else {
                        ForEach(lines) { line in
                            VStack(alignment: .leading, spacing: 4) {
                                if !line.heard.isEmpty {
                                    Text(line.typed ? L("文字：\(line.heard)", "Typed: \(line.heard)") : L("我：\(line.heard)", "You: \(line.heard)"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if !line.answer.isEmpty {
                                    Text(line.answer)
                                        .font(.body)
                                        .padding(10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                                }
                            }
                            .id(line.id)
                        }
                    }
                }
                .padding(14)
            }
            .onChange(of: lines.last?.id) { _, lastId in
                if let lastId {
                    proxy.scrollTo(lastId, anchor: .bottom)
                }
            }
        }
    }

    private var bottomActionBar: some View {
        VStack(spacing: 8) {
            if model.videoChat.isActive && !effectivePreviewOnly {
                HStack {
                    TextField(L("文字追问当前画面…", "Ask about what you see…"), text: $draftMessage)
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.videoChat.phase != .live)
                    Button(L("发送", "Send")) {
                        let t = draftMessage
                        if model.sendVideoChatText(t) {
                            draftMessage = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.videoChat.phase != .live || draftMessage.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            HStack(spacing: 10) {
                if model.videoChat.isActive {
                    if !effectivePreviewOnly {
                        Button(model.videoChat.muted ? L("已静音", "Muted") : L("麦克风", "Mic")) { model.toggleVideoChatMute() }
                            .buttonStyle(.bordered)
                            .tint(model.videoChat.muted ? .red : .secondary)
                        Button(model.videoChat.echoGate ? L("防回声", "Echo Gate") : L("可打断", "Barge-In")) { model.toggleVideoChatEchoGate() }
                            .buttonStyle(.bordered)
                        AudioRoutePickerButton()
                            .frame(width: 34, height: 34)
                    }
                    Spacer()
                    Button(L("停止", "Stop"), role: .destructive) {
                        model.stopVideoChat()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        if selectedPreviewOnly {
                            // 路线 B 仅预览模式绝不触碰 AVAudioSession，避免打断官方 Gemini App
                            audioWarning = nil
                        }
                        // 先停稳语音助手与同传的旧播放器，再配置视频音频路由并启动推流，避免旧播放器抢回 .playback
                        let preview = selectedPreviewOnly
                        let mode = audioMode
                        model.startVideoChat(previewOnly: preview) {
                            if !preview {
                                audioWarning = IOSAudioRoute.configure(mode: mode)
                            }
                        }
                    } label: {
                        Label(selectedPreviewOnly ? L("开始 RTMP 预览", "Start RTMP Preview") : L("开始 Gemini 视频对话", "Start Gemini Video Chat"), systemImage: "video.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!model.isConnected || model.isSyncingMedia || model.isStartingVideoChat || model.selectedLocalIp.isEmpty || (!selectedPreviewOnly && model.aiSettings.apiKey.isEmpty))
                }
            }
        }
        .padding(12)
    }

    private var customRtmpSheet: some View {
        NavigationStack {
            Form {
                Section(L("自定义 RTMP 直播地址", "Custom RTMP Stream URL")) {
                    TextField("rtmp://...", text: $model.customRtmpUrl)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker(L("清晰度", "Resolution"), selection: $customResolution) {
                        Text("480p").tag(1)
                        Text("720p").tag(2)
                        Text("1080p").tag(3)
                    }
                    Picker(L("帧率", "FPS"), selection: $customFps) {
                        Text("15 fps").tag(15)
                        Text("24 fps").tag(24)
                        Text("30 fps").tag(30)
                    }
                }
                Section {
                    if model.isCustomStreaming {
                        Button(L("停止推流", "Stop Streaming"), role: .destructive) {
                            model.stopCustomRtmpStream()
                        }
                    } else {
                        Button(L("开始直播推流", "Start Push")) {
                            model.startCustomRtmpStream(url: model.customRtmpUrl, resolution: customResolution, fps: customFps)
                        }
                        .disabled(!model.isConnected || model.videoChat.isActive || model.isSyncingMedia || model.isBluetoothSnapping || model.aiPhotoBusy || model.aiPhase != .idle || model.translate.isActive || model.customRtmpUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } footer: {
                    Text(L("支持 OBS、B 站、YouTube 等标准 RTMP 推流地址，推流前请确保眼镜已配置同一 Wi-Fi 或个人热点。",
                           "Supports standard RTMP ingest URLs (OBS / YouTube / Bilibili). Make sure glasses have joined Wi-Fi or your hotspot first."))
                }
            }
            .navigationTitle(L("自定义 RTMP 推流", "Custom RTMP"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("关闭", "Close")) { showCustomRtmpSheet = false } }
            }
        }
    }

    private var wifiSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L("Wi-Fi 或个人热点名称（SSID）", "Wi-Fi or Hotspot Name (SSID)"), text: $model.wifiSsid)
                        .textInputAutocapitalization(.never)
                    SecureField(L("密码（开放网络留空）", "Password (blank if open)"), text: $model.wifiPassword)
                    Button(L("发送给眼镜", "Send to Glasses")) { model.sendWifiToGlasses() }
                        .disabled(!model.isConnected || model.wifiSsid.isEmpty)
                } footer: {
                    Text(model.wifiStatus.isEmpty
                         ? L("请确保眼镜与本机在同一 Wi-Fi，或连接本机个人热点（常见 IP 172.20.10.1）。",
                             "Ensure glasses share your Wi-Fi or join your iPhone Personal Hotspot (typically 172.20.10.1).")
                         : model.wifiStatus)
                }
            }
            .navigationTitle(L("眼镜 Wi-Fi", "Glasses Wi-Fi"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("关闭", "Close")) { showWifiSheet = false } }
            }
        }
    }

    private var fullScreenOverlay: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            IOSPreviewImageCanvas(previewState: model.previewState, isActive: model.videoChat.isActive)
                .ignoresSafeArea()
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) {
                showFullScreenChrome.toggle()
            }
        }
        .overlay(alignment: .topTrailing) {
            if showFullScreenChrome {
                Button { fullScreenPreview = false } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title)
                        .foregroundStyle(.white.opacity(0.85))
                        .padding()
                }
            }
        }
        .task {
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.easeOut(duration: 0.3)) {
                showFullScreenChrome = false
            }
        }
    }
}

import SwiftUI
import XiaoLinkCore

/// 独立帧画布子视图：仅在视频帧刷新时重绘自身，不触发外层聊天/控制栏重算
private struct MacPreviewImageCanvas: View {
    let previewState: VideoPreviewState
    let placeholderText: String

    var body: some View {
        if let cg = previewState.image {
            Image(decorative: cg, scale: 1.0)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 16))
        } else {
            VStack(spacing: 8) {
                Image(systemName: "video.slash")
                    .font(.system(size: 36))
                    .foregroundStyle(.white.opacity(0.6))
                Text(placeholderText)
                    .foregroundStyle(.white.opacity(0.8))
                    .font(.callout)
            }
        }
    }
}

struct MacVideoChatView: View {
    @Bindable var model: GlassesAppModel
    @State private var draftMessage = ""
    @State private var showWifiSheet = false
    @State private var selectedPreviewOnly = false
    @State private var customResolution = 2
    @State private var customFps = 30

    private var effectivePreviewOnly: Bool {
        model.videoChat.isActive ? model.videoChat.previewOnly : selectedPreviewOnly
    }

    var body: some View {
        HStack(spacing: 0) {
            // 左侧：实时第一视角视频画面 + 推流与控制栏
            ScrollView {
                VStack(spacing: 16) {
                    videoCanvas
                    MacSurfaceCard(padding: 16) {
                        VStack(spacing: 14) {
                            controlBar
                            Divider()
                            wifiAndNetworkBar
                        }
                    }
                    customRtmpBar
                }
                .padding(20)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // 右侧：Gemini Live 实时对话文字记录 + 文本追问
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.blue)
                    Text(L("Gemini Live 对话记录", "Gemini Live Transcript"))
                        .font(.headline)
                    Spacer()
                    if model.videoChat.speaking {
                        MacStatusPill(text: L("回复中", "Speaking"), systemImage: "waveform", tint: .blue)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(MacTheme.elevatedSurface)

                Divider()

                ScrollViewReader { proxy in
                    let allLines = model.videoChat.lines + (model.videoChat.current.map { [$0] } ?? [])
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if allLines.isEmpty {
                                VStack(spacing: 10) {
                                    Image(systemName: "waveform.circle")
                                        .font(.system(size: 32))
                                        .foregroundStyle(.tertiary)
                                    Text(L("等待实时视频对话", "Ready for Live Vision"))
                                        .font(.subheadline.weight(.semibold))
                                    Text(L("戴好眼镜并确保与 Mac 连入同一 Wi-Fi，点击「开始」后即可直接说话。回复将通过 Mac 扬声器或耳机播放。",
                                           "Put on your glasses on the same Wi-Fi as your Mac and click Start. Audio replies play through Mac speakers or headphones."))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 16)
                                .padding(.top, 44)
                            } else {
                                ForEach(allLines) { line in
                                    VStack(alignment: .leading, spacing: 6) {
                                        if !line.heard.isEmpty {
                                            Text(line.typed ? L("文字提问：\(line.heard)", "Typed: \(line.heard)") : L("我：\(line.heard)", "You: \(line.heard)"))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 4)
                                        }
                                        if !line.answer.isEmpty {
                                            Text(line.answer)
                                                .font(.callout)
                                                .textSelection(.enabled)
                                                .padding(12)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                        .fill(Color.accentColor.opacity(0.10))
                                                )
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                        .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.75)
                                                )
                                        }
                                    }
                                    .id(line.id)
                                }
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: allLines.last?.id) { _, lastId in
                        if let lastId {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }

                Divider()
                HStack(spacing: 8) {
                    TextField(L("输入文字追问眼前看到的画面…", "Ask about what you see…"), text: $draftMessage)
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.videoChat.phase != .live || effectivePreviewOnly)
                        .onSubmit { sendDraft() }
                    Button(L("发送", "Send")) { sendDraft() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.videoChat.phase != .live || effectivePreviewOnly || draftMessage.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(12)
                .background(MacTheme.elevatedSurface)
            }
            .frame(width: 310)
            .frame(maxHeight: .infinity)
            .background(MacTheme.elevatedSurface.opacity(0.6))
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(L("实时视频对话", "Video Chat"))
        .sheet(isPresented: $showWifiSheet) {
            wifiConfigSheet
        }
        .onAppear {
            model.refreshLocalIps()
            if model.videoChat.isActive {
                selectedPreviewOnly = model.videoChat.previewOnly
            }
        }
    }

    private var videoCanvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(MacTheme.cinemaGradient)

            MacPreviewImageCanvas(previewState: model.previewState, placeholderText: statusPlaceholder)

            VStack {
                HStack(spacing: 8) {
                    if model.videoChat.isActive {
                        let badgeText = (model.videoChat.phase == .live && effectivePreviewOnly)
                            ? L("预览中", "Preview")
                            : model.videoChat.phase.localizedTitle
                        badge(badgeText, color: model.videoChat.phase == .live ? (effectivePreviewOnly ? .green : .red) : .orange)
                        if !effectivePreviewOnly {
                            badge("1 FPS → Gemini", color: .black.opacity(0.55))
                        }
                    }
                    Spacer()
                }
                Spacer()
                HStack {
                    let info = [
                        model.videoChat.streamResolution.isEmpty ? nil : model.videoChat.streamResolution,
                        model.videoChat.framesSent > 0 ? L("已发 \(model.videoChat.framesSent) 帧", "\(model.videoChat.framesSent) frames") : nil,
                        model.videoChat.rtmpClient.map { L("来源 \($0)", "From \($0)") },
                    ].compactMap { $0 }.joined(separator: " · ")
                    if !info.isEmpty {
                        Text(info)
                            .font(.caption.monospaced())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    Spacer()
                }
            }
            .padding(14)
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxHeight: 420)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 14, y: 6)
    }

    private var controlBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker(L("模式", "Mode"), selection: Binding(
                    get: { effectivePreviewOnly },
                    set: { selectedPreviewOnly = $0 }
                )) {
                    Text(L("Gemini Live 对话", "Gemini Live")).tag(false)
                    Text(L("仅画面预览", "Preview Only")).tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(model.videoChat.isActive)
                .frame(maxWidth: 320)

                Spacer()

                if model.videoChat.isActive {
                    if !effectivePreviewOnly {
                        Button(model.videoChat.muted ? L("已静音", "Muted") : L("麦克风", "Mic")) {
                            model.toggleVideoChatMute()
                        }
                        .buttonStyle(.bordered)
                        .tint(model.videoChat.muted ? .red : .secondary)

                        Button(model.videoChat.echoGate ? L("防回声静音", "Echo Gate") : L("允许打断", "Barge-In")) {
                            model.toggleVideoChatEchoGate()
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(L("停止", "Stop"), role: .destructive) {
                        model.stopVideoChat()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button(L("开始", "Start")) {
                        model.startVideoChat(previewOnly: selectedPreviewOnly)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isConnected || model.isSyncingMedia || model.selectedLocalIp.isEmpty || (!selectedPreviewOnly && model.aiSettings.apiKey.isEmpty))
                }
            }

            if let err = model.videoChat.error {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var wifiAndNetworkBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("本机接收 IP（RTMP :1935）", "Local RTMP IP (:1935)")).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Picker(L("本机 IP", "Local IP"), selection: $model.selectedLocalIp) {
                        ForEach(model.localIps) { item in
                            Text(item.label).tag(item.ip)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 110, maxWidth: 180)
                    Button { model.refreshLocalIps() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            Divider().frame(height: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("眼镜 Wi-Fi", "Glasses Wi-Fi")).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(model.wifiSsid.isEmpty ? L("尚未配置", "Not configured") : model.wifiSsid)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if !model.wifiStatus.isEmpty {
                        Text("· \(model.wifiStatus)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button(L("配置 Wi-Fi", "Wi-Fi")) { showWifiSheet = true }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private var customRtmpBar: some View {
        MacSurfaceCard(padding: 14, cornerRadius: 14) {
            DisclosureGroup(L("自定义 RTMP 直播推流（OBS / B站 / YouTube）", "Custom RTMP Live Stream (OBS / YouTube / Bilibili)")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("rtmp://...", text: $model.customRtmpUrl)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                        Picker("", selection: $customResolution) {
                            Text("480p").tag(1)
                            Text("720p").tag(2)
                            Text("1080p").tag(3)
                        }
                        .frame(width: 86)
                        Picker("", selection: $customFps) {
                            Text("15 fps").tag(15)
                            Text("24 fps").tag(24)
                            Text("30 fps").tag(30)
                        }
                        .frame(width: 86)
                        if model.isCustomStreaming {
                            Button(L("停止推流", "Stop"), role: .destructive) {
                                model.stopCustomRtmpStream()
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button(L("开始推流", "Push")) {
                                model.startCustomRtmpStream(url: model.customRtmpUrl, resolution: customResolution, fps: customFps)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.isConnected || model.isSyncingMedia || model.videoChat.isActive || model.customRtmpUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                .padding(.top, 8)
            }
            .font(.subheadline.weight(.medium))
        }
    }

    private var wifiConfigSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("配置眼镜 Wi-Fi", "Configure Glasses Wi-Fi")).font(.title3.bold())
            Text(L("眼镜推流前需加入与 Mac 相同的局域网 Wi-Fi。发送后眼镜会自动连接并回传 IP。",
                   "Glasses must join the same Wi-Fi as your Mac before streaming. They will connect automatically and report their IP."))
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField(L("Wi-Fi 名称（SSID）", "Wi-Fi Name (SSID)"), text: $model.wifiSsid)
                .textFieldStyle(.roundedBorder)
            SecureField(L("Wi-Fi 密码（开放网络可留空）", "Password (leave blank for open network)"), text: $model.wifiPassword)
                .textFieldStyle(.roundedBorder)
            if !model.wifiStatus.isEmpty {
                Text(model.wifiStatus).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L("关闭", "Close")) { showWifiSheet = false }
                Button(L("发送给眼镜", "Send to Glasses")) { model.sendWifiToGlasses() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isConnected || model.wifiSsid.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private var statusPlaceholder: String {
        switch model.videoChat.phase {
        case .idle: return L("戴好眼镜后点击「开始」，Mac 监听 :1935 接收实时画面", "Wear your glasses and click Start to receive live video on :1935")
        case .starting: return L("正在启动本地 RTMP 接收端并通知眼镜推流…", "Starting local RTMP listener and signaling glasses…")
        case .waitingVideo: return L("已监听 :1935，等待眼镜连入推流…", "Listening on :1935, waiting for glasses stream…")
        case .live: return L("画面已接入", "Stream active")
        case .reconnecting: return L("正在重连 Gemini…", "Reconnecting to Gemini…")
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color, in: Capsule())
    }

    private func sendDraft() {
        let text = draftMessage
        if model.sendVideoChatText(text) {
            draftMessage = ""
        }
    }
}

import SwiftUI
import UIKit
import XiaoLinkCore

struct IOSDeviceView: View {
    @Bindable var model: GlassesAppModel
    @Bindable var ble: IOSBleManager
    @Bindable var autoReconnect: IOSAutoReconnectController
    let handoff: IOSHandoffController
    @State private var cloudPassword = ""
    @State private var verifyCode = ""
    @State private var useEmail2FA = true
    @State private var showCloudSheet = false
    @State private var showKeyEditor = false
    @State private var showAllNearbyDevices = false
    @State private var previewSnapItem: LocalMediaItem? = nil
    @State private var audioRoute = IOSAudioRouteMonitor()

    private var recentVisualMedia: [LocalMediaItem] {
        Array(model.localMedia.filter { $0.kind != .audio }.prefix(8))
    }

    private var visibleDevices: [DiscoveredBleDevice] {
        if showAllNearbyDevices { return ble.discoveredDevices }
        return ble.discoveredDevices.filter { dev in
            let lower = dev.name.lowercased()
            return lower.contains("glass")
                || dev.name.contains("眼镜")
                || lower.contains("o95")
                || lower.contains("662d")
                || dev.id.uuidString == model.blePeripheralId
        }
    }

    private var hasRememberedGlasses: Bool {
        UUID(uuidString: model.blePeripheralId) != nil
    }

    var body: some View {
        NavigationStack {
            List {
                // 黑曜石钛金属硬件 Hero 卡片
                Section {
                    heroBannerCard
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                }

                // 拍照/媒体/AI 大核通道疑似被另一台设备占用时的提示卡片
                if model.isConnected && model.isAr1ChannelSuspectedOccupied {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.title3)
                                    .foregroundStyle(.orange)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(L("拍照 / 媒体 / AI 通道可能被另一台设备占用",
                                           "Photo / Media / AI Channel May Be Held by Another Device"))
                                        .font(.subheadline.weight(.semibold))
                                    Text(handoff.peers.isEmpty
                                         ? L("BLE 仅连上了眼镜小核（另一台设备如 Mac 可能仍连着眼镜）。请先在另一端点击「让出给其他设备」，或点下方「重新接管」。",
                                             "BLE only reached the low-power core. Release the glasses on the other device, or tap Reclaim below.")
                                         : L("检测到 \(handoff.peerNames) 在线，可点下方「重新接管」通知其让出并重新连接。",
                                             "\(handoff.peerNames) is online. Tap Reclaim to ask it to release and reconnect."))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            HStack {
                                Button {
                                    let target = visibleDevices.first.map { ($0.id, $0.name) }
                                    Task { await handoff.reclaimAr1(target: target) }
                                } label: {
                                    Label(handoff.isSwitching ? L("接管中…", "Reclaiming…") : L("重新接管", "Reclaim"), systemImage: "arrow.triangle.2.circlepath")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.small)
                                .disabled(handoff.isSwitching)
                                Spacer()
                            }
                            .padding(.leading, 30)
                        }
                        .padding(.vertical, 4)
                    }
                }

                // BLE 已断开/已让出，但 iPhone 传统蓝牙音频仍连着眼镜时的明确提示（与 Mac 端对称）
                if !model.isConnected && !model.isConnecting && audioRoute.isOutputOnGlasses {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "headphones.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L("iPhone 仍连接着眼镜传统蓝牙（音频占用中）",
                                       "iPhone Still Holds Glasses Classic Bluetooth"))
                                    .font(.subheadline.weight(.semibold))
                                Text(L("App 的 BLE 已释放，但 iOS 不允许 App 断开系统传统蓝牙。若另一台设备（如 Mac）无法从眼镜出声，请下拉控制中心长按「蓝牙」图标点一下眼镜断开。",
                                       "App BLE is released, but iOS blocks apps from disconnecting system Classic Bluetooth. Swipe down Control Center, long-press Bluetooth, and tap your glasses to disconnect audio."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                // BLE 已连上但传统蓝牙 A2DP 音频尚未连回眼镜时的清晰提示与原生路由入口
                if model.isConnected && !model.videoChat.isActive && !audioRoute.isOutputOnGlasses {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "speaker.wave.2.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L("传统蓝牙尚未连接（当前输出：\(audioRoute.currentOutputName)）",
                                       "Classic Bluetooth Not Connected (\(audioRoute.currentOutputName))"))
                                    .font(.subheadline.weight(.semibold))
                                Text(L("BLE 已连接，但 iOS 不允许 App 自动拉起传统蓝牙音频。可下拉控制中心长按「蓝牙」图标（或前往「设置 → 蓝牙」）点一下眼镜；连上后即可从眼镜出声。",
                                       "BLE is connected, but iOS blocks apps from auto-connecting Classic Bluetooth audio. Swipe down Control Center, long-press Bluetooth (or open Settings → Bluetooth), and tap your glasses."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            AudioRoutePickerButton()
                                .frame(width: 34, height: 34)
                        }
                        .padding(.vertical, 4)
                    }
                }

                // 连接后的快捷硬件控制磁贴
                if model.isConnected {
                    Section(L("快捷控制", "Quick Controls")) {
                        let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                        LazyVGrid(columns: cols, spacing: 10) {
                            IOSActionTile(title: L("远程拍照", "Photo"), icon: "camera.fill") {
                                model.takePhoto()
                            }
                            IOSActionTile(
                                title: model.isBluetoothSnapping ? L("快拍中…", "Snapping…") : L("蓝牙快拍", "BT Snap"),
                                icon: "camera.viewfinder",
                                active: model.isBluetoothSnapping,
                                activeTint: .blue,
                                disabled: model.isBluetoothSnapping || model.isSyncingMedia
                            ) {
                                model.quickSnapOverBluetooth()
                            }
                            IOSActionTile(
                                title: model.isRecordingVideo ? L("停止录像", "Stop") : L("开始录像", "Video"),
                                icon: model.isRecordingVideo ? "stop.fill" : "video.fill",
                                active: model.isRecordingVideo
                            ) {
                                model.toggleVideo()
                            }
                            IOSActionTile(
                                title: model.isAudioRecording ? L("停止录音", "Stop Audio") : L("眼镜录音", "Audio"),
                                icon: model.isAudioRecording ? "stop.circle.fill" : "waveform",
                                active: model.isAudioRecording
                            ) {
                                model.toggleAudioRecording()
                            }
                            let wakeDisabled = model.aiPhase == .idle && (
                                model.isBluetoothSnapping
                                || model.aiPhotoBusy
                                || model.isSyncingMedia
                                || model.isCustomStreaming
                                || model.videoChat.isActive
                                || model.isStartingVideoChat
                                || model.translate.isActive
                                || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                            IOSActionTile(
                                title: model.aiPhase == .idle ? L("唤醒助手", "Wake AI") : model.aiPhase.localizedTitle,
                                icon: model.aiPhase == .idle ? "mic.fill" : "waveform.circle.fill",
                                active: model.aiPhase != .idle,
                                activeTint: .purple,
                                disabled: wakeDisabled
                            ) {
                                if model.aiPhase == .idle {
                                    model.triggerAiWake()
                                } else {
                                    model.stopAiAssistant()
                                }
                            }
                            IOSActionTile(title: L("校准时钟", "Clock"), icon: "clock.arrow.circlepath") {
                                if let cmd = GlassesCommands.catalog.first(where: { $0.key == "set_time" }) {
                                    model.sendCommand(cmd)
                                }
                            }
                        }
                        .padding(.vertical, 4)

                        if model.aiPhase != .idle {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(
                                    model.aiPhase == .listening
                                        ? L("语音助手聆听中，请直接说话…", "Voice assistant listening — speak now…")
                                        : (model.aiPhase == .thinking
                                            ? L("语音助手思考中…", "Voice assistant thinking…")
                                            : L("语音助手播报回答中…", "Voice assistant speaking…"))
                                )
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.purple)
                                Spacer()
                                Button(L("停止", "Stop"), role: .destructive) {
                                    model.stopAiAssistant()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }

                        if !model.bluetoothSnapStatus.isEmpty {
                            HStack(spacing: 8) {
                                if model.isBluetoothSnapping {
                                    ProgressView().controlSize(.small)
                                }
                                Text(model.bluetoothSnapStatus)
                                    .font(.caption)
                                    .foregroundStyle(model.bluetoothSnapFailed ? .red : .green)
                                Spacer()
                                if let snap = model.lastBluetoothSnapItem, !model.isBluetoothSnapping && !model.bluetoothSnapFailed {
                                    Button(L("查看", "View")) { previewSnapItem = snap }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                }
                            }
                        }

                        // 直接展示最近蓝牙快拍与已同步照片的真实画面（无需先点「查看」）
                        if !recentVisualMedia.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(L("最近照片（点击放大）", "Recent Photos (Tap to View)"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(recentVisualMedia) { item in
                                            Button {
                                                previewSnapItem = item
                                            } label: {
                                                IOSMediaThumbnailView(item: item, pixelSize: 280, cornerRadius: 10)
                                                    .frame(width: 84, height: 84)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                }

                // 附近眼镜 BLE 连接区
                Section {
                    HStack {
                        HStack(spacing: 6) {
                            if ble.isScanning { ProgressView().controlSize(.small) }
                            Text(ble.isScanning ? L("正在搜索附近眼镜…", "Scanning for glasses…") : ble.bluetoothStateText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if hasRememberedGlasses && !model.isConnected && !model.isConnecting {
                            Button(L("忘记", "Forget")) {
                                autoReconnect.pauseByUser(ble: ble)
                                handoff.clearYielded()
                                model.forgetSavedGlasses()
                                ble.resetSavedCharacteristics()
                                ble.startScan()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button(ble.isScanning ? L("停止", "Stop") : L("搜索", "Scan")) {
                            ble.isScanning ? ble.stopScan() : ble.startScan()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if visibleDevices.isEmpty {
                        VStack(spacing: 6) {
                            Text(ble.isScanning
                                 ? L("未发现小米 AI 眼镜，请展开镜腿保持开机", "Looking for Xiaomi AI Glasses… keep temples open")
                                 : L("暂未发现小米 AI 眼镜，点击「搜索」重新扫描", "No Xiaomi AI Glasses found. Tap Scan to retry"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    } else {
                        ForEach(visibleDevices) { dev in
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(dev.isLikelyGlasses ? Color.blue.opacity(0.14) : Color(.tertiarySystemFill))
                                        .frame(width: 36, height: 36)
                                    Image(systemName: dev.isLikelyGlasses ? "eyeglasses" : "dot.radiowaves.left.and.right")
                                        .foregroundStyle(dev.isLikelyGlasses ? .blue : .secondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(dev.name).font(.subheadline.weight(.semibold))
                                        if dev.alreadyConnectedBySystem {
                                            IOSStatusPill(text: L("系统已连", "System"), tint: .green)
                                        }
                                    }
                                    let rssiText = dev.alreadyConnectedBySystem ? L("系统已连接", "System connected") : L("信号 \(dev.rssi) dBm", "RSSI \(dev.rssi) dBm")
                                    Text(rssiText)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.isConnected && dev.isLikelyGlasses {
                                    IOSStatusPill(text: L("已连接", "Connected"), dotColor: .green, tint: .green)
                                } else {
                                    Button(L("连接", "Connect")) {
                                        takeOver(target: (dev.id, dev.name))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(!model.isValidEncryptKey || model.isConnecting || handoff.isSwitching)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    if !ble.discoveredDevices.isEmpty {
                        Toggle(L("显示其他附近蓝牙设备", "Show other nearby Bluetooth devices"), isOn: $showAllNearbyDevices)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(L("附近眼镜", "Nearby Glasses"))
                } footer: {
                    Text(L("连接前请先关闭官方「小米眼镜」App 避免抢占；首次连接如弹出系统蓝牙配对框请点「配对」。",
                           "Close the official Mi Glasses app before connecting. Tap Pair if iOS shows a Bluetooth pairing prompt."))
                }

                // 密钥与小米云区（已就绪时折叠，避免页面杂乱）
                Section(L("小米云与连接密钥", "Xiaomi Cloud & Key")) {
                    HStack {
                        if model.isValidEncryptKey {
                            Label(
                                L("密钥已就绪（\(model.encryptKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).count / 2) 字节）",
                                  "Key Ready (\(model.encryptKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).count / 2) B)"),
                                systemImage: "lock.shield.fill"
                            )
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.green)
                        } else {
                            Label(L("尚未配置 encrypt_key", "Missing encrypt_key"), systemImage: "key.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Button(model.isCloudLoggedIn ? L("小米云账号", "Cloud Account") : L("小米云获取", "Xiaomi Cloud")) {
                            showCloudSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if !model.cloudStatus.isEmpty {
                        Text(model.cloudStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if showKeyEditor || !model.isValidEncryptKey {
                        SecureField(L("或手动粘贴 32 位十六进制密钥", "Or paste 32-char hex key"), text: $model.encryptKeyHex)
                            .font(.callout.monospaced())
                            .textInputAutocapitalization(.never)
                        if !model.encryptKeyHex.isEmpty && !model.isValidEncryptKey {
                            Text(L("密钥格式无效（需至少 16 字节 / 32 位十六进制字符）", "Invalid key format (at least 16 bytes / 32 hex chars)"))
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    if model.isValidEncryptKey {
                        Button(showKeyEditor ? L("收起密钥编辑", "Hide Key Editor") : L("手动编辑密钥", "Edit Key Manually")) {
                            withAnimation { showKeyEditor.toggle() }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("MiGlass")
            .onAppear {
                showKeyEditor = !model.isValidEncryptKey
                audioRoute.refresh()
                if !model.isConnected && !ble.isScanning {
                    ble.startScan()
                }
            }
            .onChange(of: model.isConnected) { _, connected in
                audioRoute.refresh()
                if connected && ble.isScanning {
                    ble.stopScan()
                }
            }
            .onChange(of: model.isValidEncryptKey) { _, valid in
                if valid { showKeyEditor = false }
            }
            .onChange(of: model.isAr1ChannelSuspectedOccupied) { _, occupied in
                if occupied {
                    handoff.autoReclaimIfPeerAvailable(target: visibleDevices.first.map { ($0.id, $0.name) })
                }
            }
            .onChange(of: handoff.peers) { _, _ in
                handoff.autoReclaimIfPeerAvailable(target: visibleDevices.first.map { ($0.id, $0.name) })
            }
            .sheet(isPresented: $showCloudSheet) {
                cloudLoginSheet
            }
            .sheet(item: $previewSnapItem) { item in
                IOSMediaViewerSheet(model: model, item: item)
            }
        }
    }

    private var heroBannerCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                IOSGlassesArtworkView(size: 66, cornerRadius: 16, glowing: model.isConnected)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(L("小米 AI 眼镜", "Xiaomi AI Glasses"))
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("O95")
                            .font(.caption2.monospaced().bold())
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.12), in: Capsule())
                        Spacer(minLength: 4)
                        if let bat = model.batteryPercent {
                            IOSStatusPill(
                                text: "\(bat)%",
                                systemImage: bat <= 15 ? "battery.25percent" : "battery.75percent",
                                tint: bat <= 15 ? .red : .secondary,
                                onDarkSurface: true
                            )
                        }
                    }
                    HStack(spacing: 6) {
                        let unconfigured = !model.isConnected && !model.isConnecting && !hasRememberedGlasses && !model.isValidEncryptKey
                        let controlText = unconfigured
                            ? L("尚未配对", "Not Paired")
                            : (isYielded ? L("已让出", "Handed Off") : model.connectionState.localizedTitle)
                        IOSStatusPill(
                            text: L("BLE · \(controlText)", "BLE · \(controlText)"),
                            dotColor: model.isConnected ? .green : (model.isConnecting ? .orange : .white.opacity(0.45)),
                            tint: model.isConnected ? .green : (model.isConnecting ? .orange : .secondary),
                            onDarkSurface: true
                        )
                        IOSStatusPill(
                            text: audioRoute.isOutputOnGlasses
                                ? L("传统蓝牙 · 已连接", "Classic BT · On")
                                : L("传统蓝牙 · 未连接", "Classic BT · Off"),
                            dotColor: audioRoute.isOutputOnGlasses ? .green : (model.isConnected ? .orange : .white.opacity(0.45)),
                            tint: audioRoute.isOutputOnGlasses ? .green : (model.isConnected ? .orange : .secondary),
                            onDarkSurface: true
                        )
                    }
                }
                Spacer(minLength: 4)
            }

            if !model.isConnected && !model.isConnecting && !model.isValidEncryptKey {
                Text(L("先点下方「小米云获取」拉取密钥，再点击附近眼镜一键连接。",
                       "Tap Xiaomi Cloud below to fetch your key, then connect to nearby glasses."))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
            } else if isYielded {
                Text(yieldedExplanation)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            } else if !model.connectionDetail.isEmpty && model.connectionDetail != model.connectionState.localizedTitle {
                Text(model.connectionDetail)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(2)
            }

            if model.isValidEncryptKey && !handoff.peers.isEmpty && !model.isConnecting {
                Label(
                    model.isConnected
                        ? L("\(handoff.peerNames) 在线，可在该设备上直接接管", "\(handoff.peerNames) online; you can take over from there")
                        : L("\(handoff.peerNames) 在线，接管时会自动通知其让出", "\(handoff.peerNames) online; taking over will ask it to release the glasses"),
                    systemImage: "dot.radiowaves.left.and.right"
                )
                .font(.caption)
                .foregroundStyle(.white.opacity(0.72))
            }

            HStack(spacing: 10) {
                if model.isConnected || model.isConnecting {
                    heroButton(
                        model.isConnecting ? L("取消连接", "Cancel") : L("断开连接", "Disconnect"),
                        icon: "xmark.circle.fill"
                    ) {
                        autoReconnect.pauseByUser(ble: ble)
                        model.disconnect()
                    }
                    heroButton(L("让出给其他设备", "Hand Off"), icon: "arrow.left.arrow.right", prominent: true) {
                        handoff.release()
                    }
                } else if model.isValidEncryptKey {
                    heroButton(
                        handoff.isSwitching ? L("正在切换…", "Switching…") : L("接管眼镜", "Take Over Glasses"),
                        icon: "bolt.horizontal.fill",
                        prominent: true
                    ) {
                        connectPrimary()
                    }
                    .disabled(!canTakeOver)
                    .opacity(canTakeOver ? 1 : 0.5)
                    // 只要尚未处于「已让出」状态（即使刚点过断开连接），都允许明确点「让出给其他设备」
                    if !handoff.hasYielded {
                        heroButton(L("让出给其他设备", "Hand Off"), icon: "arrow.left.arrow.right") {
                            handoff.release()
                        }
                    }
                }
            }
        }
        .padding(16)
        .background {
            ZStack {
                IOSTheme.heroGradient
                RadialGradient(
                    colors: [(model.isConnected ? Color.green : Color.blue).opacity(0.25), .clear],
                    center: UnitPoint(x: 0.16, y: 0.35),
                    startRadius: 8,
                    endRadius: 180
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.white.opacity(0.15), lineWidth: 1)
        )
    }

    private var isYielded: Bool {
        handoff.hasYielded && !model.isConnected && !model.isConnecting
    }

    private var yieldedExplanation: String {
        let lead = handoff.yieldedToName.map { L("眼镜已让出给 \($0)。", "Glasses handed off to \($0). ") } ?? ""
        return lead + L("已释放 App 连接并停止后台抢连。若另一设备仍提示被占用，请在控制中心轻点断开蓝牙。",
                        "The app connection is released and background reconnect is off. If the other device still says the glasses are busy, tap Bluetooth off in Control Center.")
    }

    private var canTakeOver: Bool {
        !handoff.isSwitching && (!visibleDevices.isEmpty || hasRememberedGlasses)
    }

    private func heroButton(_ title: String, icon: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .padding(.horizontal, 6)
                .background(prominent ? Color.accentColor : .white.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(prominent ? 0 : 0.24), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    /// 所有手动连接入口都先通知在线设备让出，再发起连接
    private func takeOver(target: (id: UUID, name: String)?) {
        Task { await handoff.takeOver(target: target) }
    }

    private func connectPrimary() {
        // 没有扫描到设备时传 nil，由自动重连控制器使用已保存的眼镜
        takeOver(target: visibleDevices.first.map { ($0.id, $0.name) })
    }

    private var cloudLoginSheet: some View {
        NavigationStack {
            Form {
                if model.isCloudLoggedIn {
                    Section(L("已登录小米账号", "Signed In")) {
                        LabeledContent("Xiaomi ID", value: model.cloudLoggedInUserId)
                        if !model.cloudAccount.isEmpty {
                            LabeledContent(L("账号", "Account"), value: model.cloudAccount)
                        }
                        Button(model.cloudBusy ? L("刷新中…", "Refreshing…") : L("免密刷新设备列表", "Refresh Devices")) {
                            model.cloudLogin(password: "")
                        }
                        .disabled(model.cloudBusy)
                        Button(L("退出登录", "Sign Out"), role: .destructive) {
                            model.cloudLogout()
                        }
                    }
                } else {
                    Section(L("登录小米账号拉取 encrypt_key", "Sign In to Fetch encrypt_key")) {
                        TextField(L("邮箱 / 手机号 / 小米 ID", "Email / Phone / Xiaomi ID"), text: $model.cloudAccount)
                            .textInputAutocapitalization(.never)
                        SecureField(L("密码", "Password"), text: $cloudPassword)
                        Button(model.cloudBusy ? L("登录中…", "Signing In…") : L("登录并拉取密钥", "Sign In & Fetch Key")) {
                            let p = cloudPassword
                            cloudPassword = ""
                            model.cloudLogin(password: p)
                        }
                        .disabled(model.cloudBusy || model.cloudAccount.isEmpty)
                    }
                }

                if let need = model.cloudNeeds2FA {
                    Section(L("二次验证", "Two-Factor Verification")) {
                        if need.email && need.sms {
                            Picker(L("验证方式", "Method"), selection: $useEmail2FA) {
                                Text(L("邮箱", "Email")).tag(true)
                                Text(L("短信", "SMS")).tag(false)
                            }
                            .pickerStyle(.segmented)
                        }
                        let emailFlag = (need.email && need.sms) ? useEmail2FA : need.email
                        Button(model.cloudCodeSent ? L("重新发送验证码", "Resend Code") : L("发送验证码", "Send Code")) {
                            model.cloudSendCode(email: emailFlag)
                        }
                        if model.cloudCodeSent {
                            TextField(L("输入验证码", "Verification Code"), text: $verifyCode)
                                .keyboardType(.numberPad)
                            Button(L("提交验证", "Verify")) {
                                let c = verifyCode
                                verifyCode = ""
                                model.cloudVerifyCode(email: emailFlag, code: c)
                            }
                        }
                    }
                }

                if !model.cloudStatus.isEmpty {
                    Section(L("状态", "Status")) {
                        Text(model.cloudStatus).font(.footnote)
                    }
                }

                if !model.cloudDevices.isEmpty {
                    Section(L("已绑定设备（点击使用）", "Bound Devices (Tap to Use)")) {
                        ForEach(model.cloudDevices) { dev in
                            let isApplied = !dev.encryptKey.isEmpty
                                && model.encryptKeyHex.caseInsensitiveCompare(dev.encryptKey) == .orderedSame
                            Button {
                                model.useCloudDevice(dev)
                                showCloudSheet = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(dev.name.isEmpty ? dev.model : dev.name)
                                            .foregroundStyle(.primary)
                                        Text("\(dev.model) · \(dev.mac)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if isApplied {
                                        IOSStatusPill(text: L("已应用", "Applied"), systemImage: "checkmark", tint: .green)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(L("小米云取密钥", "Xiaomi Cloud Key"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("关闭", "Close")) { showCloudSheet = false }
                }
            }
        }
    }
}

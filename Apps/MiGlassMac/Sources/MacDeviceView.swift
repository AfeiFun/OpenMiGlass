import AppKit
import SwiftUI
import XiaoLinkCore

/// 统一的 Mac 眼镜候选项：对外屏蔽 BLE / SPP 底层差异，按 MAC 与设备名严格去重
private struct UnifiedGlassesCandidate: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String
    let isLikelyGlasses: Bool
    let pairedAddress: String?
    let bleId: UUID?
    let sortScore: Int
}

struct MacDeviceView: View {
    @Bindable var model: GlassesAppModel
    @Bindable var ble: BleGattManager
    let handoff: MacHandoffController
    @State private var pairedDevices: [MacPairedDevice] = []
    @State private var selectedCandidateId: String? = nil
    @State private var pendingFallbackSPP: (name: String, address: String)? = nil
    @State private var showAllNearbyDevices = false
    @State private var showKeyEditor = false
    @State private var cloudPassword = ""
    @State private var verificationCode = ""
    @State private var useEmail2FA = true
    @State private var classicAudio = MacBluetoothStatusMonitor()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                heroBannerCard
                if model.isConnected && model.isAr1ChannelSuspectedOccupied {
                    ar1OccupiedBannerCard
                }
                if let audioBanner = classicAudioBannerCard {
                    audioBanner
                }
                if model.isConnected {
                    quickActionsCard
                }
                HStack(alignment: .top, spacing: 18) {
                    bluetoothCard
                        .frame(maxWidth: .infinity)
                    xiaomiCloudCard
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(24)
        }
        .navigationTitle(L("设备连接", "Device"))
        .onAppear {
            refreshDevices()
            classicAudio.updateTargetAddress(model.selectedAddress)
            classicAudio.refresh()
            showKeyEditor = !model.isValidEncryptKey
            if !model.isConnected && !ble.isScanning {
                ble.startScan()
            }
        }
        .onChange(of: model.selectedAddress) { _, addr in
            classicAudio.updateTargetAddress(addr)
        }
        .onChange(of: model.isConnected) { _, connected in
            classicAudio.refresh()
            if connected {
                pendingFallbackSPP = nil
                handoff.clearYielded()
                if ble.isScanning { ble.stopScan() }
            }
        }
        .onChange(of: handoff.hasYielded) { _, _ in
            classicAudio.refresh()
        }
        .onChange(of: model.isAr1ChannelSuspectedOccupied) { _, occupied in
            if occupied {
                handoff.autoReclaimIfPeerAvailable(model: model) { connectPrimary() }
            }
        }
        .onChange(of: handoff.peers) { _, _ in
            handoff.autoReclaimIfPeerAvailable(model: model) { connectPrimary() }
        }
        .onChange(of: model.connectionState) { _, state in
            if state == .failed, let fallback = pendingFallbackSPP {
                pendingFallbackSPP = nil
                // 已让出眼镜后不再用经典蓝牙回退重连
                guard !handoff.hasYielded else { return }
                model.connect(using: RFCOMMLink(name: fallback.name, address: fallback.address))
            }
        }
        .onChange(of: model.isValidEncryptKey) { _, valid in
            if valid { showKeyEditor = false }
        }
        .onChange(of: ble.discoveredDevices) { _, _ in
            autoSelectLikelyGlasses()
        }
    }

    /// 合并系统已配对眼镜与附近发现的设备，按 MAC 与名称严格去重为单一列表
    private var unifiedCandidates: [UnifiedGlassesCandidate] {
        var result: [UnifiedGlassesCandidate] = []
        var seenAddresses = Set<String>()
        var seenNames = Set<String>()
        var matchedBleIds = Set<UUID>()

        // 1. 纳入「经典蓝牙已连且具备 SPP 通道」的眼镜（排除仅 BLE 绑定、connected=false 的记录，后者应走 BLE GATT）
        let savedMac = model.selectedAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        for paired in pairedDevices where paired.isClassicSPPReady {
            let normAddr = paired.address.uppercased()
            guard !seenAddresses.contains(normAddr) else { continue }
            let matchesSavedMac = !savedMac.isEmpty && normAddr == savedMac.uppercased()
            guard paired.isLikelyGlasses || matchesSavedMac else { continue }
            seenAddresses.insert(normAddr)
            seenNames.insert(paired.name.lowercased())

            let matchingBle = ble.discoveredDevices.first(where: {
                $0.name.caseInsensitiveCompare(paired.name) == .orderedSame
            })
            if let mb = matchingBle { matchedBleIds.insert(mb.id) }
            let subtitle = L("已就绪 · \(normAddr)", "Ready · \(normAddr)")
            result.append(UnifiedGlassesCandidate(
                id: "paired:\(normAddr)",
                name: paired.name,
                subtitle: subtitle,
                isLikelyGlasses: true,
                pairedAddress: normAddr,
                bleId: matchingBle?.id,
                sortScore: 1000
            ))
        }

        // 2. 附近发现的 BLE 设备（排除与上面同名的眼镜，避免同一副眼镜出现两行）
        for dev in ble.discoveredDevices where !matchedBleIds.contains(dev.id) {
            let isGlassesName = dev.name.lowercased().contains("glass") || dev.name.contains("眼镜")
            if isGlassesName && seenNames.contains(dev.name.lowercased()) {
                continue
            }
            if !showAllNearbyDevices && !isGlassesName {
                continue
            }
            if isGlassesName { seenNames.insert(dev.name.lowercased()) }
            let signalText = dev.rssi != 0
                ? L("信号 \(dev.rssi) dBm", "Signal \(dev.rssi) dBm")
                : L("附近设备", "Nearby")
            result.append(UnifiedGlassesCandidate(
                id: "ble:\(dev.id.uuidString)",
                name: dev.name,
                subtitle: signalText,
                isLikelyGlasses: isGlassesName || dev.isLikelyGlasses,
                pairedAddress: nil,
                bleId: dev.id,
                sortScore: (isGlassesName ? 800 : 100) + dev.rssi
            ))
        }

        return result.sorted { $0.sortScore > $1.sortScore }
    }

    private var hasRememberedGlasses: Bool {
        !model.selectedAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || UUID(uuidString: model.blePeripheralId) != nil
    }

    private var canConnect: Bool {
        guard model.isValidEncryptKey else { return false }
        if !unifiedCandidates.isEmpty { return true }
        return hasRememberedGlasses
    }

    private var isYielded: Bool {
        handoff.hasYielded && !model.isConnected && !model.isConnecting
    }

    /// 接力提示：让出后的状态与下一步，或同网在线的其他设备
    private var handoffHint: String? {
        if isYielded {
            if handoff.classicReleaseFailed {
                return L("App 已断开，但系统仍占用眼镜。请在「系统设置 → 蓝牙」中断开眼镜，其他设备才能连接",
                         "The app disconnected, but macOS still holds the glasses. Disconnect them in System Settings → Bluetooth so other devices can connect")
            }
            if let name = handoff.yieldedToName {
                return L("眼镜已让出给 \(name)，点「接管眼镜」可切回这台 Mac", "Glasses handed off to \(name). Take over to switch back to this Mac")
            }
            return L("已让出眼镜，现在可以在其他设备上连接", "Glasses released. You can now connect them from another device")
        }
        guard !handoff.peers.isEmpty else { return nil }
        if model.isConnected {
            return L("\(handoff.peerNames) 在线，可在该设备上直接接管", "\(handoff.peerNames) online; you can take over from there")
        }
        guard !model.isConnecting else { return nil }
        return L("\(handoff.peerNames) 在线，接管时会自动通知其让出", "\(handoff.peerNames) online; taking over will ask it to release the glasses")
    }

    // MARK: - 顶部黑曜石钛金属硬件 Hero 卡片

    private var heroBannerCard: some View {
        HStack(spacing: 20) {
            MacGlassesArtworkView(size: 80, cornerRadius: 20, glowing: model.isConnected)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text(L("小米 AI 眼镜", "Xiaomi AI Glasses"))
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.white)
                    Text("O95 · 662D")
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.10), in: Capsule())
                }

                HStack(spacing: 8) {
                    let isUnconfigured = !model.isConnected && !model.isConnecting && !hasRememberedGlasses && !model.isValidEncryptKey
                    let controlStateLabel = isUnconfigured
                        ? L("尚未配对", "Not Paired")
                        : (isYielded ? L("已让出", "Handed Off") : model.connectionState.localizedTitle)
                    MacStatusPill(
                        text: L("BLE · \(controlStateLabel)", "BLE · \(controlStateLabel)"),
                        dotColor: model.isConnected ? .green : (model.isConnecting ? .orange : Color.white.opacity(0.45)),
                        tint: model.isConnected ? .green : (model.isConnecting ? .orange : .secondary),
                        onDarkSurface: true
                    )

                    let audioConnected = classicAudio.isClassicAudioConnected
                    let audioOnGlasses = classicAudio.isAudioOutputOnGlasses
                    let audioLabel: String = {
                        if audioConnected && audioOnGlasses {
                            return L("传统蓝牙 · 已连接", "Classic BT · Connected")
                        } else if audioConnected {
                            return L("传统蓝牙 · 已连（非默认输出）", "Classic BT · Connected")
                        } else {
                            return L("传统蓝牙 · 未连接", "Classic BT · Off")
                        }
                    }()
                    let audioDotColor: Color = audioConnected
                        ? (audioOnGlasses ? .green : .blue)
                        : (model.isConnected ? .orange : Color.white.opacity(0.45))
                    let audioTint: Color = audioConnected
                        ? (audioOnGlasses ? .green : .blue)
                        : (model.isConnected ? .orange : .secondary)
                    MacStatusPill(
                        text: audioLabel,
                        dotColor: audioDotColor,
                        tint: audioTint,
                        onDarkSurface: true
                    )

                    if let bat = model.batteryPercent {
                        MacStatusPill(
                            text: "\(bat)%",
                            systemImage: bat <= 15 ? "battery.25percent" : "battery.75percent",
                            tint: bat <= 15 ? .red : .secondary,
                            onDarkSurface: true
                        )
                    }
                    if model.isConnected {
                        MacStatusPill(
                            text: model.cameraStatusLabel,
                            systemImage: "camera.fill",
                            tint: .secondary,
                            onDarkSurface: true
                        )
                    }
                }

                if !model.isConnected && !model.isConnecting && !model.isValidEncryptKey {
                    Text(L("请先在右侧登录小米云账号拉取密钥，再从左侧搜索并连接附近眼镜",
                           "Sign in to Xiaomi Cloud on the right to fetch your key, then connect your glasses on the left"))
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.68))
                        .lineLimit(1)
                } else if let hint = handoffHint {
                    Label(hint, systemImage: "arrow.left.arrow.right")
                        .font(.caption)
                        .foregroundStyle(handoff.classicReleaseFailed && isYielded ? Color.orange : Color.white.opacity(0.72))
                        .lineLimit(2)
                } else if !model.connectionDetail.isEmpty && model.connectionDetail != model.connectionState.localizedTitle {
                    Text(model.connectionDetail)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 10) {
                if model.isConnected || model.isConnecting {
                    Button {
                        Task { await handoff.yield(model: model) }
                    } label: {
                        Label(L("让出给其他设备", "Hand Off to Another Device"), systemImage: "arrow.left.arrow.right")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(handoff.isSwitching)
                    .help(L("断开眼镜并释放这台 Mac 的系统蓝牙连接，让 iPhone 等设备可以立即连接",
                            "Disconnects the glasses and releases this Mac's system Bluetooth link so another device can connect right away"))

                    Button {
                        model.disconnect()
                    } label: {
                        Label(model.isConnecting ? L("取消连接", "Cancel") : L("断开连接", "Disconnect"), systemImage: "xmark.circle.fill")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.14), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.26), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(handoff.isSwitching)
                } else {
                    Button {
                        takeOver { connectPrimary() }
                    } label: {
                        Label(handoff.isSwitching ? L("正在切换…", "Switching…") : L("接管眼镜", "Take Over Glasses"), systemImage: "bolt.horizontal.fill")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canConnect || handoff.isSwitching)
                }
            }
        }
        .padding(22)
        .background {
            ZStack {
                MacTheme.heroGradient
                RadialGradient(
                    colors: [
                        (model.isConnected ? Color.green : Color.blue).opacity(0.26),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.14, y: 0.5),
                    startRadius: 10,
                    endRadius: 220
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.18), Color.white.opacity(0.04)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.16), radius: 14, y: 6)
    }

    /// 拍照/媒体/AI 大核通道疑似被后台其他设备占用时的提示卡片与自动/手动重接管入口
    private var ar1OccupiedBannerCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("拍照 / 媒体 / AI 通道可能被另一台设备占用",
                       "Photo / Media / AI Channel May Be Held by Another Device"))
                    .font(.subheadline.weight(.semibold))
                Text(handoff.peers.isEmpty
                     ? L("BLE 仅连上了眼镜小核（常见于 iPhone 在后台仍连着眼镜）。点亮 iPhone 打开 MiGlass 后会自动让出并重连，也可直接点右侧「重新接管」。",
                         "BLE only reached the low-power core (often because iPhone still holds BLE in background). Open MiGlass on iPhone to auto-handoff, or click Reclaim.")
                     : L("检测到 \(handoff.peerNames) 在线，点击右侧「重新接管」可通知其让出并重新获取完整通道。",
                         "\(handoff.peerNames) is online. Click Reclaim to ask it to release and reconnect."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await handoff.reclaimAr1(model: model) { connectPrimary() } }
            } label: {
                Label(handoff.isSwitching ? L("接管中…", "Reclaiming…") : L("重新接管", "Reclaim"), systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(handoff.isSwitching)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.orange.opacity(0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
        )
    }

    /// 传统蓝牙（音频）状态与一键操作条：以 CoreAudio 真实音频上线状态为准，所有操作提供明确即时反馈
    private var classicAudioBannerCard: AnyView? {
        if model.isConnected && !model.videoChat.isActive && (!classicAudio.isClassicAudioConnected || !classicAudio.isAudioOutputOnGlasses) {
            let needsClassicConnect = !classicAudio.isClassicAudioConnected
            return AnyView(
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: needsClassicConnect ? "speaker.slash.circle.fill" : "speaker.wave.2.circle.fill")
                            .font(.title2)
                            .foregroundStyle(needsClassicConnect ? .orange : .blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(needsClassicConnect
                                 ? L("传统蓝牙尚未连接（当前输出：\(classicAudio.currentOutputName)）",
                                     "Classic Bluetooth Not Connected (Output: \(classicAudio.currentOutputName))")
                                 : L("传统蓝牙已连接，但 Mac 声音尚未切到眼镜（当前：\(classicAudio.currentOutputName)）",
                                     "Classic Bluetooth Connected, Output on \(classicAudio.currentOutputName)"))
                                .font(.subheadline.weight(.semibold))
                            Text(needsClassicConnect
                                 ? L("BLE 已连接，但系统尚未建立眼镜 A2DP 音频通道。可先点「连接传统蓝牙」尝试拉起，或直接打开系统蓝牙设置点一下眼镜。",
                                     "BLE is connected, but macOS has not established the A2DP audio profile yet. Try Connect Classic BT or click the glasses in Bluetooth Settings.")
                                 : L("点右侧按钮可将 Mac 默认音频输出切换至小米 AI 眼镜。",
                                     "Switch Mac default audio output to Xiaomi AI Glasses."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if needsClassicConnect {
                            HStack(spacing: 8) {
                                Button {
                                    connectClassicAudio()
                                } label: {
                                    Label(classicAudio.isUpdatingClassicAudio ? L("连接中…", "Connecting…") : L("连接传统蓝牙", "Connect Classic BT"), systemImage: "headphones")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .disabled(classicAudio.isUpdatingClassicAudio || handoff.isSwitching)

                                Button {
                                    openMacBluetoothSettings()
                                } label: {
                                    Label(L("打开蓝牙设置", "Bluetooth Settings"), systemImage: "gear")
                                }
                                .buttonStyle(.bordered)
                            }
                        } else {
                            Button {
                                switchMacOutputToGlasses()
                            } label: {
                                Label(L("切到眼镜出声", "Route Audio to Glasses"), systemImage: "speaker.wave.2.fill")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }

                    if !classicAudio.actionFeedback.isEmpty {
                        Text(classicAudio.actionFeedback)
                            .font(.caption)
                            .foregroundStyle(classicAudio.actionFeedbackIsError ? .orange : .green)
                            .padding(.leading, 36)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill((needsClassicConnect ? Color.orange : Color.blue).opacity(0.09))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder((needsClassicConnect ? Color.orange : Color.blue).opacity(0.25), lineWidth: 1)
                )
            )
        }

        if !model.isConnected && !model.isConnecting && (classicAudio.isClassicAudioConnected || classicAudio.isBasebandConnected) {
            return AnyView(
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: "headphones.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Mac 仍连接着眼镜传统蓝牙（当前输出：\(classicAudio.currentOutputName)）",
                                   "Mac Still Holds Glasses Classic Bluetooth (Output: \(classicAudio.currentOutputName))"))
                                .font(.subheadline.weight(.semibold))
                            Text(L("BLE 未连接，但传统蓝牙仍占着这台 Mac，可能影响 iPhone 等其他设备出声。",
                                   "BLE is disconnected, but Classic Bluetooth is still connected to this Mac and may block audio on other devices."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            disconnectClassicAudio()
                        } label: {
                            Label(classicAudio.isUpdatingClassicAudio ? L("断开中…", "Disconnecting…") : L("断开传统蓝牙", "Disconnect Classic BT"), systemImage: "xmark.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(classicAudio.isUpdatingClassicAudio || handoff.isSwitching)
                    }
                    if !classicAudio.actionFeedback.isEmpty {
                        Text(classicAudio.actionFeedback)
                            .font(.caption)
                            .foregroundStyle(classicAudio.actionFeedbackIsError ? .orange : .green)
                            .padding(.leading, 36)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.orange.opacity(0.09))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
                )
            )
        }

        return nil
    }

    private func switchMacOutputToGlasses() {
        classicAudio.refresh()
        if let name = MacAudioRoute.switchToGlassesIfAvailable() {
            classicAudio.actionFeedbackIsError = false
            classicAudio.actionFeedback = L("已将 Mac 默认音频切换至「\(name)」", "Switched Mac default audio to \"\(name)\"")
            model.appendLog(classicAudio.actionFeedback)
        } else {
            classicAudio.actionFeedbackIsError = true
            classicAudio.actionFeedback = L(
                "未在 macOS 音频设备中找到眼镜，请点「打开蓝牙设置」连接一下眼镜后再试",
                "Glasses audio device not found in macOS; open Bluetooth Settings and connect the glasses first"
            )
            model.appendLog(classicAudio.actionFeedback)
        }
        classicAudio.refresh()
    }

    private func openMacBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }

    private func connectClassicAudio() {
        guard !classicAudio.isUpdatingClassicAudio else { return }
        classicAudio.isUpdatingClassicAudio = true
        classicAudio.actionFeedbackIsError = false
        classicAudio.actionFeedback = L("正在尝试拉起传统蓝牙音频通道…", "Attempting to connect Classic Bluetooth audio…")
        Task { @MainActor in
            defer {
                classicAudio.isUpdatingClassicAudio = false
                classicAudio.refresh()
            }
            let targetName = unifiedCandidates.first(where: { $0.isLikelyGlasses })?.name ?? "Xiaomi AI Glasses"
            _ = await RFCOMMLink.wakeClassicLink(name: targetName, address: model.selectedAddress, seconds: 5)
            // 最多等待 2s 让 coreaudiod 注册 A2DP 设备
            for _ in 0..<8 {
                if MacAudioRoute.hasGlassesAudioDevice() { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            if let name = MacAudioRoute.switchToGlassesIfAvailable() {
                classicAudio.actionFeedbackIsError = false
                classicAudio.actionFeedback = L("传统蓝牙已连接，Mac 默认输出已切至「\(name)」", "Classic Bluetooth connected; Mac output switched to \"\(name)\"")
                model.appendLog(classicAudio.actionFeedback)
            } else {
                classicAudio.actionFeedbackIsError = true
                classicAudio.actionFeedback = L(
                    "macOS 未自动建立 A2DP 音频通道（可能仅连了 BLE 或音频仍在 iPhone 上）。请点右侧「打开蓝牙设置」在列表里点一下眼镜。",
                    "macOS did not start the A2DP audio profile automatically. Click Bluetooth Settings on the right and connect the glasses there."
                )
                model.appendLog(classicAudio.actionFeedback)
            }
        }
    }

    private func disconnectClassicAudio() {
        guard !classicAudio.isUpdatingClassicAudio else { return }
        classicAudio.isUpdatingClassicAudio = true
        classicAudio.actionFeedbackIsError = false
        classicAudio.actionFeedback = L("正在断开传统蓝牙…", "Disconnecting Classic Bluetooth…")
        Task { @MainActor in
            defer {
                classicAudio.isUpdatingClassicAudio = false
                classicAudio.refresh()
            }
            let ok = await RFCOMMLink.releaseClassicLink(
                address: model.selectedAddress,
                maxWaitSeconds: 1.5,
                log: { [weak model] msg in model?.appendLog(msg) }
            )
            classicAudio.actionFeedbackIsError = !ok
            classicAudio.actionFeedback = ok
                ? L("已断开眼镜传统蓝牙并恢复 Mac 音频输出", "Disconnected Classic Bluetooth and restored Mac audio output")
                : L("系统仍占用传统蓝牙，请打开「系统设置 → 蓝牙」手动断开", "macOS still holds Classic Bluetooth; disconnect it in System Settings → Bluetooth")
        }
    }

    // MARK: - 硬件快捷控制栏（连接后显示）

    private var quickActionsCard: some View {
        MacSurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                MacCardHeader(
                    icon: "bolt.fill",
                    iconColor: .blue,
                    title: L("快捷控制", "Quick Controls"),
                    subtitle: L("通过蓝牙即时触发眼镜拍照、录像、录音与语音唤醒", "Trigger glasses camera, audio recording, and voice wake instantly")
                )
                HStack(spacing: 10) {
                    MacActionTile(
                        title: L("远程拍照", "Take Photo"),
                        icon: "camera.fill"
                    ) { model.takePhoto() }

                    MacActionTile(
                        title: model.isBluetoothSnapping ? L("快拍中…", "Snapping…") : L("蓝牙快拍", "BT Snap"),
                        icon: "camera.viewfinder",
                        active: model.isBluetoothSnapping,
                        activeTint: .blue,
                        disabled: model.isBluetoothSnapping || model.isSyncingMedia
                    ) { model.quickSnapOverBluetooth() }

                    MacActionTile(
                        title: model.isRecordingVideo ? L("停止录像", "Stop Video") : L("开始录像", "Record Video"),
                        icon: model.isRecordingVideo ? "stop.fill" : "video.fill",
                        active: model.isRecordingVideo
                    ) { model.toggleVideo() }

                    MacActionTile(
                        title: model.isAudioRecording ? L("停止录音", "Stop Audio") : L("眼镜录音", "Record Audio"),
                        icon: model.isAudioRecording ? "stop.circle.fill" : "waveform",
                        active: model.isAudioRecording
                    ) { model.toggleAudioRecording() }

                    let wakeDisabled = model.aiPhase == .idle && (
                        model.aiPhotoBusy
                        || model.isBluetoothSnapping
                        || model.isSyncingMedia
                        || model.isCustomStreaming
                        || model.videoChat.isActive
                        || model.isStartingVideoChat
                        || model.translate.isActive
                        || model.aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    MacActionTile(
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

                    MacActionTile(
                        title: L("校准时钟", "Sync Clock"),
                        icon: "clock.arrow.circlepath"
                    ) {
                        if let cmd = GlassesCommands.catalog.first(where: { $0.key == "set_time" }) {
                            model.sendCommand(cmd)
                        }
                    }
                }
                if model.aiPhase != .idle {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(
                            model.aiPhase == .listening
                                ? L("语音助手聆听中，请直接对着眼镜说话…", "Voice assistant listening — speak now…")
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
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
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
                            Button(L("打开照片", "Open Photo")) {
                                NSWorkspace.shared.open(snap.url)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button(L("访达中显示", "Reveal")) {
                                NSWorkspace.shared.activateFileViewerSelecting([snap.url])
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    // MARK: - 左侧：附近眼镜与密钥状态

    private var bluetoothCard: some View {
        MacSurfaceCard {
            VStack(alignment: .leading, spacing: 14) {
                MacCardHeader(
                    icon: "wave.3.right",
                    iconColor: .blue,
                    title: L("附近眼镜", "Nearby Glasses"),
                    subtitle: ble.isScanning ? L("正在搜索附近设备…", "Scanning nearby…") : L("自动匹配最佳蓝牙链路", "Auto-selects best Bluetooth link")
                ) {
                    HStack(spacing: 6) {
                        if hasRememberedGlasses && !model.isConnected && !model.isConnecting {
                            Button(L("忘记", "Forget")) { forgetGlasses() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        Button(ble.isScanning ? L("停止", "Stop") : L("搜索", "Scan")) {
                            refreshDevices()
                            ble.isScanning ? ble.stopScan() : ble.startScan()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if MacBluetoothPermission.isDenied {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(L("未授予蓝牙权限。请在「系统设置 → 隐私与安全性 → 蓝牙」中允许 MiGlass Mac。",
                               "Bluetooth permission denied. Allow MiGlass Mac in System Settings → Privacy & Security → Bluetooth."))
                            .font(.callout)
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                } else if unifiedCandidates.isEmpty {
                    VStack(spacing: 8) {
                        if ble.isScanning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "eyeglasses")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                        }
                        Text(ble.isScanning
                             ? L("正在搜索附近的小米 AI 眼镜…", "Searching for nearby Xiaomi AI Glasses…")
                             : L("未发现小米 AI 眼镜", "No Xiaomi AI Glasses found"))
                            .font(.subheadline.weight(.medium))
                        Text(L("请展开镜腿确保眼镜已唤醒，且未被手机蓝牙占连。",
                               "Open the temples to wake the glasses and ensure they aren't occupied by another phone."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                    .background(MacTheme.subtleFill, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    VStack(spacing: 8) {
                        ForEach(unifiedCandidates) { item in
                            let isSelected = (selectedCandidateId == item.id)
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(item.isLikelyGlasses ? Color.blue.opacity(0.14) : Color.primary.opacity(0.06))
                                        .frame(width: 38, height: 38)
                                    Image(systemName: item.isLikelyGlasses ? "eyeglasses" : "dot.radiowaves.left.and.right")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(item.isLikelyGlasses ? .blue : .secondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(item.subtitle)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if model.isConnected && item.isLikelyGlasses {
                                    MacStatusPill(text: L("已连接", "Connected"), dotColor: .green, tint: .green)
                                } else {
                                    Button(L("连接", "Connect")) {
                                        selectedCandidateId = item.id
                                        takeOver { connectCandidate(item) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(!model.isValidEncryptKey || model.isConnecting || handoff.isSwitching)
                                }
                            }
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.10) : MacTheme.subtleFill)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.06), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { selectedCandidateId = item.id }
                        }
                    }
                }

                if !ble.discoveredDevices.isEmpty {
                    Toggle(L("显示其他附近蓝牙设备", "Show other nearby Bluetooth devices"), isOn: $showAllNearbyDevices)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                // 密钥区：已就绪时折叠为优雅的状态胶囊，避免默认大蓝框聚焦视觉噪音
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        if model.isValidEncryptKey {
                            Label(
                                L("连接密钥已就绪（\(model.encryptKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).count / 2) 字节）",
                                  "Encryption Key Ready (\(model.encryptKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).count / 2) B)"),
                                systemImage: "lock.shield.fill"
                            )
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.green)
                        } else {
                            Label(L("连接密钥（encrypt_key）", "Encryption Key (encrypt_key)"), systemImage: "key.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Button(showKeyEditor ? L("收起", "Hide") : L("手动编辑", "Edit")) {
                            withAnimation(.easeInOut(duration: 0.18)) { showKeyEditor.toggle() }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    if showKeyEditor || !model.isValidEncryptKey {
                        SecureField(
                            L("32 位十六进制密钥（建议从右侧小米云自动拉取）", "32-char hex key (or fetch from Xiaomi Cloud →)"),
                            text: $model.encryptKeyHex
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())

                        if !model.encryptKeyHex.isEmpty && !model.isValidEncryptKey {
                            Text(L("格式无效：需至少 16 字节（32 位十六进制字符）", "Invalid format: at least 16 bytes (32 hex chars)"))
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 右侧：小米云账号与绑定设备

    private var xiaomiCloudCard: some View {
        MacSurfaceCard {
            VStack(alignment: .leading, spacing: 14) {
                MacCardHeader(
                    icon: "icloud.fill",
                    iconColor: .indigo,
                    title: L("小米云账号", "Xiaomi Cloud"),
                    subtitle: L("自动拉取已绑定眼镜的通信密钥", "Fetch bound glasses encryption keys")
                ) {
                    if model.isCloudLoggedIn {
                        Button(L("退出", "Sign Out")) { model.cloudLogout() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }

                if model.isCloudLoggedIn {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color.green.opacity(0.15))
                                .frame(width: 36, height: 36)
                            Image(systemName: "checkmark.seal.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.green)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.cloudAccount.isEmpty ? "ID \(model.cloudLoggedInUserId)" : model.cloudAccount)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text("Xiaomi ID · \(model.cloudLoggedInUserId)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(model.cloudBusy ? L("刷新中…", "Refreshing…") : L("刷新设备", "Refresh")) {
                            model.cloudLogin(password: "")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(model.cloudBusy)
                    }
                    .padding(12)
                    .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.green.opacity(0.22), lineWidth: 1)
                    )
                } else {
                    Text(L("密码仅发往小米官方服务器（account.xiaomi.com），拉取后的密钥安全存入本机钥匙串。",
                           "Credentials go directly to account.xiaomi.com. Keys are stored safely in Keychain."))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    VStack(spacing: 8) {
                        TextField(L("邮箱 / 手机号 / 小米 ID", "Email / Phone / Xiaomi ID"), text: $model.cloudAccount)
                            .textFieldStyle(.roundedBorder)
                        SecureField(L("密码", "Password"), text: $cloudPassword)
                            .textFieldStyle(.roundedBorder)
                    }

                    Button {
                        let pwd = cloudPassword
                        cloudPassword = ""
                        model.cloudLogin(password: pwd)
                    } label: {
                        Text(model.cloudBusy ? L("正在登录…", "Signing In…") : L("登录并拉取密钥", "Sign In & Fetch Key"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.cloudBusy || model.cloudAccount.isEmpty)
                }

                if let need = model.cloudNeeds2FA {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("小米账号需要二次验证", "Two-Factor Verification Required"))
                            .font(.subheadline.bold())
                        if need.email && need.sms {
                            Picker(L("方式", "Method"), selection: $useEmail2FA) {
                                Text(L("邮箱验证码", "Email Code")).tag(true)
                                Text(L("短信验证码", "SMS Code")).tag(false)
                            }
                            .pickerStyle(.segmented)
                        }
                        let emailFlag = (need.email && need.sms) ? useEmail2FA : need.email
                        HStack {
                            Button(model.cloudCodeSent ? L("重新发送", "Resend") : L("发送验证码", "Send Code")) {
                                model.cloudSendCode(email: emailFlag)
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.cloudBusy)
                            if model.cloudCodeSent {
                                TextField(L("验证码", "Code"), text: $verificationCode)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 110)
                                Button(L("验证", "Verify")) {
                                    let code = verificationCode
                                    verificationCode = ""
                                    model.cloudVerifyCode(email: emailFlag, code: code)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.cloudBusy || verificationCode.isEmpty)
                            }
                        }
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                }

                if !model.cloudStatus.isEmpty {
                    Text(model.cloudStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !model.cloudDevices.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("账号下已绑定眼镜", "Bound Glasses"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(model.cloudDevices) { dev in
                            let isApplied = !dev.encryptKey.isEmpty
                                && model.encryptKeyHex.caseInsensitiveCompare(dev.encryptKey) == .orderedSame
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name.isEmpty ? dev.model : dev.name)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text("\(dev.model) · \(dev.mac)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if isApplied {
                                    MacStatusPill(text: L("已应用", "Applied"), systemImage: "checkmark", tint: .green)
                                } else {
                                    Button(L("使用密钥", "Use Key")) { model.useCloudDevice(dev) }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                }
                            }
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isApplied ? Color.green.opacity(0.08) : MacTheme.subtleFill)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isApplied ? Color.green.opacity(0.24) : Color.primary.opacity(0.06), lineWidth: 1)
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - 统一连接调度（对用户隐藏底层通道差异）

    private func refreshDevices() {
        pairedDevices = RFCOMMLink.pairedDevices()
        autoSelectLikelyGlasses()
    }

    private func autoSelectLikelyGlasses() {
        if selectedCandidateId == nil, let first = unifiedCandidates.first(where: { $0.isLikelyGlasses }) {
            selectedCandidateId = first.id
        }
    }

    private func forgetGlasses() {
        selectedCandidateId = nil
        handoff.clearYielded()
        model.forgetSavedGlasses()
        ble.resetSavedCharacteristics()
        refreshDevices()
        ble.startScan()
    }

    /// 所有手动连接入口都先通知在线设备让出，再发起连接
    private func takeOver(_ connect: @escaping @MainActor () -> Void) {
        Task { await handoff.takeOver(model: model, connect: connect) }
    }

    private func connectPrimary() {
        refreshDevices()
        if let id = selectedCandidateId, let item = unifiedCandidates.first(where: { $0.id == id }) {
            connectCandidate(item)
            return
        }
        if let first = unifiedCandidates.first {
            selectedCandidateId = first.id
            connectCandidate(first)
            return
        }
        // 回退到上次记忆的设备（优先 BLE GATT，失败时自动静默回退 Classic SPP）
        let savedMac = model.selectedAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingPaired = pairedDevices.first(where: { $0.isClassicSPPReady && !savedMac.isEmpty && $0.address.caseInsensitiveCompare(savedMac) == .orderedSame })
            ?? pairedDevices.first(where: { $0.isClassicSPPReady && $0.isLikelyGlasses })
        if let savedId = UUID(uuidString: model.blePeripheralId) {
            let name = ble.retrievePeripheralName(id: savedId) ?? matchingPaired?.name ?? "Xiaomi AI Glasses"
            if let mp = matchingPaired {
                pendingFallbackSPP = (mp.name, mp.address)
            }
            model.connect(using: ble.makeBluetoothLink(for: savedId, name: name))
            return
        }
        if let paired = matchingPaired {
            pendingFallbackSPP = nil
            model.connect(using: RFCOMMLink(name: paired.name, address: paired.address))
            return
        }
    }

    private func connectCandidate(_ item: UnifiedGlassesCandidate) {
        refreshDevices()
        pendingFallbackSPP = nil
        // 统一主路径：优先走苹果生态标准 BLE GATT (FE95 / 005F / 005E, deviceType=1)，
        // 因为 O95 在 BLE 配对模式下会同时挂起双模 A2DP/HFP/SPP ch=19 但仅在 BLE 响应 WearTransport；
        // 若 BLE 失败且存在经典蓝牙 SPP 通道，则自动静默回退到 RFCOMM SPP，用户无需手动切换通道。
        let fallbackAddr: String? = item.pairedAddress
            ?? pairedDevices.first(where: { $0.isClassicSPPReady && $0.isLikelyGlasses && $0.name.caseInsensitiveCompare(item.name) == .orderedSame })?.address
        let resolvedBleId: UUID? = item.bleId
            ?? ble.discoveredDevices.first(where: { $0.name.caseInsensitiveCompare(item.name) == .orderedSame })?.id
            ?? (item.isLikelyGlasses ? UUID(uuidString: model.blePeripheralId) : nil)

        if let bleId = resolvedBleId {
            if let addr = fallbackAddr {
                pendingFallbackSPP = (item.name, addr)
            }
            model.connect(using: ble.makeBluetoothLink(for: bleId, name: item.name))
            return
        }
        if let addr = fallbackAddr {
            model.connect(using: RFCOMMLink(name: item.name, address: addr))
        }
    }
}

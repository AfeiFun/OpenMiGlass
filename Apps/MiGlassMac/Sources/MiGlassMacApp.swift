import AppKit
import SwiftUI
import XiaoLinkCore

enum MacSidebarItem: String, CaseIterable, Identifiable {
    case device
    case gallery
    case videoChat
    case translate
    case assistant
    case settings
    case logs

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .device: return L("设备连接", "Device")
        case .gallery: return L("相册与同步", "Gallery & Sync")
        case .videoChat: return L("实时视频对话", "Video Chat")
        case .translate: return L("实时同传", "Live Translate")
        case .assistant: return L("AI 语音与设置", "AI & Gemini")
        case .settings: return L("眼镜设置", "Glasses Settings")
        case .logs: return L("日志与指令", "Logs & Commands")
        }
    }

    var icon: String {
        switch self {
        case .device: return "eyeglasses"
        case .gallery: return "photo.on.rectangle.angled"
        case .videoChat: return "video.fill"
        case .translate: return "character.bubble"
        case .assistant: return "sparkles"
        case .settings: return "slider.horizontal.3"
        case .logs: return "terminal"
        }
    }
}

/// 同步途中退出 App 时先关闭眼镜热点并恢复 Wi-Fi，避免 Mac 滞留在没有外网的眼镜热点上
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    var model: GlassesAppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.hasPendingMediaSyncWork else { return .terminateNow }
        Task { @MainActor in
            await model.cancelMediaSyncAndRestoreNetwork()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct MiGlassMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var model = GlassesAppModel(phoneModel: "MacBook")
    @State private var ble = BleGattManager()
    @State private var handoff = MacHandoffController()
    @State private var selection: MacSidebarItem? = .device
    @State private var didBootstrapLogging = false

    private static let logFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MiGlassMac.log")

    private func writeLogFile(_ line: String) {
        let text = line + "\n"
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: Self.logFileURL.path),
           let fh = try? FileHandle(forWritingTo: Self.logFileURL) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? FileManager.default.createDirectory(at: Self.logFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.logFileURL)
        }
    }

    private func applyDockIcon() {
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: icnsURL) {
            NSApplication.shared.applicationIconImage = img
        } else if let img = NSImage(named: "AppIcon") ?? NSImage(named: "GlassesHero") {
            NSApplication.shared.applicationIconImage = img
        }
    }

    var body: some Scene {
        WindowGroup("MiGlass Mac") {
            NavigationSplitView {
                List(selection: $selection) {
                    Section(L("设备", "Device")) {
                        sidebarRow(.device)
                        sidebarRow(.gallery, badge: model.localMedia.isEmpty ? nil : "\(model.localMedia.count)")
                    }
                    Section(L("AI 体验", "AI Studio")) {
                        sidebarRow(.videoChat, liveDot: model.videoChat.isActive)
                        sidebarRow(.translate, liveDot: model.translate.isActive)
                        sidebarRow(.assistant)
                    }
                    Section(L("系统", "System")) {
                        sidebarRow(.settings)
                        sidebarRow(.logs)
                    }
                }
                .listStyle(.sidebar)
                .navigationSplitViewColumnWidth(min: 196, ideal: 214)
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(spacing: 10) {
                        MacGlassesArtworkView(size: 32, cornerRadius: 8, glowing: model.isConnected)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("MiGlass")
                                .font(.system(size: 14, weight: .semibold))
                            Text("Xiaomi AI Glasses")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 10)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        Divider()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(model.isConnected ? Color.green : (model.isConnecting ? Color.orange : Color.secondary.opacity(0.45)))
                                .frame(width: 8, height: 8)
                            Text(model.connectionState.localizedTitle)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            if let bat = model.batteryPercent {
                                Label("\(bat)%", systemImage: batteryIcon(bat))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(bat <= 15 ? .red : .secondary)
                            }
                        }
                        if model.connectionDetail != model.connectionState.localizedTitle && !model.connectionDetail.isEmpty {
                            Text(model.connectionDetail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        HStack(spacing: 6) {
                            Image(systemName: "globe")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Picker(L("语言", "Language"), selection: $model.appLanguage) {
                                ForEach(AppLanguage.allCases) { lang in
                                    Text(lang.displayName).tag(lang)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .padding(.top, 4)
                    .background(.ultraThinMaterial)
                }
            } detail: {
                Group {
                    switch selection ?? .device {
                    case .device:
                        MacDeviceView(model: model, ble: ble, handoff: handoff)
                    case .gallery:
                        MacGalleryView(model: model)
                    case .videoChat:
                        MacVideoChatView(model: model)
                    case .translate:
                        MacTranslateView(model: model)
                    case .assistant:
                        MacAssistantView(model: model)
                    case .settings:
                        MacSettingsView(model: model)
                    case .logs:
                        MacLogView(model: model)
                    }
                }
                .background(MacTheme.canvasBackground)
            }
            .id(model.appLanguage)
            .frame(minWidth: 960, minHeight: 640)
            .onAppear {
                applyDockIcon()
                appDelegate.model = model
                guard !didBootstrapLogging else { return }
                didBootstrapLogging = true
                writeLogFile("=== MiGlassMac launched at \(Date()) ===")
                model.onLogAppended = { line in writeLogFile("[APP] \(line)") }
                ble.onDebugLog = { line in writeLogFile("[BLE] \(line)") }
                ble.prepareConnection = { name in
                    let connected = await RFCOMMLink.wakeClassicLink(name: name, address: model.selectedAddress)
                    writeLogFile("[BLE] 唤起经典蓝牙链路：\(connected.map { $0 ? "已连接" : "超时" } ?? "没有已配对的眼镜")")
                }
                // App 运行期间持续监听：即使不在设备页，iPhone 也能随时接管眼镜
                handoff.start(model: model)
                if CommandLine.arguments.contains("--auto-connect"),
                   model.isValidEncryptKey {
                    Task { @MainActor in
                        // 冷启动时蓝牙可能还没就绪，最多等 10s
                        for _ in 0..<40 where ble.bluetoothState != .poweredOn {
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                        guard !model.isConnected && !model.isConnecting && !handoff.hasYielded else { return }
                        if let savedId = UUID(uuidString: model.blePeripheralId) {
                            let name = ble.retrievePeripheralName(id: savedId) ?? "Xiaomi AI Glasses"
                            writeLogFile("[AUTO] auto-connecting via BLE to \(name) (\(savedId.uuidString))")
                            model.connect(using: ble.makeBluetoothLink(for: savedId, name: name))
                        } else {
                            let paired = RFCOMMLink.pairedDevices().filter(\.isClassicSPPReady)
                            let addr = model.selectedAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let glass = paired.first(where: { !addr.isEmpty && $0.address.caseInsensitiveCompare(addr) == .orderedSame })
                                ?? paired.first(where: { $0.isLikelyGlasses }) {
                                writeLogFile("[AUTO] auto-connecting via Classic SPP to \(glass.name) (\(glass.address))")
                                model.selectedAddress = glass.address
                                model.connect(using: RFCOMMLink(name: glass.name, address: glass.address))
                            }
                        }
                    }
                }
            }
        }
        .defaultSize(width: 1160, height: 750)
    }

    private func sidebarRow(_ item: MacSidebarItem, badge: String? = nil, liveDot: Bool = false) -> some View {
        HStack {
            Label(item.localizedTitle, systemImage: item.icon)
            Spacer()
            if liveDot {
                Circle()
                    .fill(.green)
                    .frame(width: 7, height: 7)
            } else if let badge {
                Text(badge)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
        }
        .tag(item)
    }

    private func batteryIcon(_ percent: Int) -> String {
        switch percent {
        case 85...100: return "battery.100percent"
        case 60..<85: return "battery.75percent"
        case 35..<60: return "battery.50percent"
        case 15..<35: return "battery.25percent"
        default: return "battery.0percent"
        }
    }
}

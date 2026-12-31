import CoreGraphics
import Foundation
import ImageIO
import Observation

public struct LogEntry: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let text: String
}

/// 独立的视频预览帧容器：避免 20 fps 视频帧触发整个设置/聊天页的 SwiftUI body 重算
@MainActor
@Observable
public final class VideoPreviewState {
    public var image: CGImage? = nil
    public init() {}
}

/// 线程安全的活跃会话路由盒，供后台队列（LiveVideoChat / AiAssistant）无锁死风险地下发眼镜指令
private final class LiveSessionRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var session: WearSession?
    private var ready = false

    func update(session: WearSession?, ready: Bool) {
        lock.withLock {
            self.session = session
            self.ready = ready
        }
    }

    func receive(_ bytes: Data) {
        let current = lock.withLock { session }
        current?.receive(bytes)
    }

    @discardableResult
    func send(_ packet: Data) -> Bool {
        let snapshot = lock.withLock { (session, ready) }
        guard snapshot.1, let s = snapshot.0 else { return false }
        s.send(packet)
        return true
    }
}

/// 确保断开时在 liveStop 写出后再关闭旧会话和链路，且仅执行一次
private final class DisconnectTeardown: @unchecked Sendable {
    private let lock = NSLock()
    private var didRun = false
    private let session: WearSession
    private let link: BluetoothLink?

    init(session: WearSession, link: BluetoothLink?) {
        self.session = session
        self.link = link
    }

    func runOnce() {
        let shouldRun = lock.withLock { () -> Bool in
            if didRun { return false }
            didRun = true
            return true
        }
        guard shouldRun else { return }
        session.close()
        link?.close()
    }
}

/// 跨 macOS 与 iOS 共享的顶层应用控制器，统一管理蓝牙会话、小米云、设置、语音助手与实时视频对话
@MainActor
@Observable
public final class GlassesAppModel {
    // MARK: - 连接与设备状态
    public var appLanguage: AppLanguage = L10n.language {
        didSet { L10n.language = appLanguage }
    }
    public var connectionState: WearSession.State = .closed {
        didSet {
            if oldValue != connectionState {
                onConnectionStateChanged?(oldValue, connectionState)
            }
        }
    }
    public var connectionDetail: String = ""
    /// 连接状态变更回调（脱离 SwiftUI 视图树，供 iOS 纯后台唤醒时直接监听断连与重挂持久连接）
    public var onConnectionStateChanged: ((_ old: WearSession.State, _ new: WearSession.State) -> Void)? = nil
    /// 本次连接是否已收到高通 AR1 大核回包（type=14/18/23：拍照/媒体/AI/MIS）
    public private(set) var isAr1ChannelResponsive: Bool = false
    /// 已收到小核回包（type=2）但大核通道持续无响应：常见于另一台设备（如后台的 iPhone/Mac）仍连着眼镜 BLE
    public private(set) var isAr1ChannelSuspectedOccupied: Bool = false
    /// AR1 通道探测等待时长（可供单元测试缩短）
    public var ar1ProbeInitialDelaySeconds: Double = 3.5
    public var ar1ProbeFollowupDelaySeconds: Double = 1.5

    /// 经典蓝牙 MAC（macOS SPP / 小米云设备 MAC）
    public var selectedAddress: String {
        didSet { defaults.set(selectedAddress, forKey: "glasses_mac") }
    }
    /// iOS CoreBluetooth 外设 UUID（独立保存，避免覆盖云端 MAC）
    public var blePeripheralId: String {
        didSet { defaults.set(blePeripheralId, forKey: "glasses_ble_peripheral_id") }
    }
    public var encryptKeyHex: String {
        didSet { secretStore.save(encryptKeyHex.trimmingCharacters(in: .whitespacesAndNewlines), account: "glasses_encrypt_key") }
    }
    public var batteryPercent: Int? = nil
    public var cameraStatusCode: Int64? = nil
    public var cameraStatusLabel: String {
        cameraStatusCode.map { GlassesEvents.cameraLabel($0) } ?? L("未知", "Unknown")
    }
    public var isRecordingVideo: Bool = false
    public var isAudioRecording: Bool = false
    public var settingsData: Data? = nil
    public var wifiSsid: String {
        didSet { defaults.set(wifiSsid, forKey: "wifi_ssid") }
    }
    public var wifiPassword: String {
        didSet { secretStore.save(wifiPassword, account: "glasses_wifi_password") }
    }
    public var wifiStatus: String = ""
    public var localIps: [NetworkAddresses.InterfaceAddress] = []
    public var selectedLocalIp: String = ""

    // MARK: - 相册、缩略图与本地同步
    public var glassesMedia: [GlassesEvents.MediaFile] = []
    public var localMedia: [LocalMediaItem] = []
    public var thumbnailRevision: Int = 0
    public var downloadingThumbnailId: String? = nil
    public var thumbnailQueueCount: Int = 0
    public var isSyncingMedia: Bool = false
    public var mediaSyncStatus: String = ""
    public var mediaSyncFailed: Bool = false
    public var mediaSyncProgress: Double = 0
    public var isBluetoothSnapping: Bool = false
    public var bluetoothSnapStatus: String = ""
    public var bluetoothSnapFailed: Bool = false
    public var lastBluetoothSnapItem: LocalMediaItem? = nil
    public var mediaDirectoryURL: URL { mediaStore.mediaDirectory }

    // MARK: - 小米云状态
    public var cloudAccount: String {
        didSet { defaults.set(cloudAccount, forKey: "cloud_user") }
    }
    public var cloudLoggedInUserId: String = ""
    public var isCloudLoggedIn: Bool { !cloudLoggedInUserId.isEmpty }
    public var cloudBusy = false
    public var cloudStatus = ""
    public var cloudDevices: [XiaomiCloud.Device] = []
    public var cloudNeeds2FA: (email: Bool, sms: Bool)? = nil
    public var cloudCodeSent = false

    // MARK: - Gemini / AI / 视频对话
    public var aiSettings: AiSettingsConfig {
        didSet { saveAiSettings() }
    }
    public var isUsingEnvApiKey: Bool {
        !envApiKey.isEmpty && aiSettings.apiKey == envApiKey
    }
    public var aiPhase: AiAssistant.Phase = .idle
    public var aiTurns: [AiTurnRecord] = []
    public var aiPhotoBusy: Bool = false
    public var translateTarget: String {
        didSet { defaults.set(translateTarget, forKey: "translate_target") }
    }
    public var translate = TranslateSnapshot()
    public var videoChat = VideoChatSnapshot()
    public private(set) var isStartingVideoChat: Bool = false
    public var customRtmpUrl: String {
        didSet { defaults.set(customRtmpUrl, forKey: "custom_rtmp_url") }
    }
    public var isCustomStreaming: Bool = false
    public let previewState = VideoPreviewState()

    // MARK: - 调试日志
    public var logs: [LogEntry] = []
    public var lastPacketDump: String = ""
    public var onLogAppended: ((String) -> Void)? = nil

    public var isConnected: Bool { connectionState == .ready }
    public var isConnecting: Bool { connectionState == .negotiating || connectionState == .authenticating }

    /// 校验 encrypt_key：去空白和冒号后应为合法十六进制，长度 >= 16 字节（通常 16 字节 / 32 hex）
    public var isValidEncryptKey: Bool {
        guard let d = Proto.fromHex(encryptKeyHex.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return d.count >= 16
    }

    /// 校验经典蓝牙 MAC 格式（XX:XX:XX:XX:XX:XX 或 XX-XX-...）
    public var isValidMacAddress: Bool {
        let trimmed = selectedAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.replacingOccurrences(of: "-", with: ":").split(separator: ":")
        guard parts.count == 6 else { return false }
        return parts.allSatisfy { $0.count == 2 && UInt8($0, radix: 16) != nil }
    }

    private let defaults: UserDefaults
    private let secretStore: SecretStore
    private let cloud: XiaomiCloud
    private let phoneModel: String
    private let envApiKey: String
    private var activeLink: BluetoothLink?
    private var session: WearSession?
    private var connectTask: Task<Void, Never>?
    public private(set) var connectionGeneration: UInt64 = 0
    private var sawSystemReplyThisSession: Bool = false
    private var ar1ProbeTask: Task<Void, Never>? = nil
    private var latestPreviewGeneration: Int = 0
    private let sessionRouter = LiveSessionRouter()

    private var assistant: AiAssistant!
    private var liveVideoChat: LiveVideoChat!
    private var liveTranslator: LiveTranslator!
    private let mediaStore: LocalMediaStore
    private let aiHistoryStore: AiHistoryStore
    private let mediaSyncPort: Int
    private let massReceiver = MassFileReceiver()
    private var thumbQueue: [String] = []
    private var thumbCurrent: String? = nil
    private var thumbStartedAt: Date = .distantPast
    private var thumbWatchdogTask: Task<Void, Never>?
    internal var thumbTimeoutSeconds: TimeInterval = 20
    internal var photoAskTimeoutSeconds: TimeInterval = 8
    internal var bluetoothSnapTimeoutSeconds: TimeInterval = 12
    internal var hotspotReplyTimeoutSeconds: TimeInterval = 15
    internal var photoVisionHandler: (@Sendable (String, String, Data, String) async throws -> String)? = nil
    private enum HotspotReply {
        case result(code: Int64, hotspot: GlassesHotspot?)
        case timeout
        case disconnected
        case cancelled
    }

    private let hotspotConnector: HotspotConnector
    private var hotspotContinuation: CheckedContinuation<HotspotReply, Never>?
    private var hotspotRequestId: UUID?
    private var hotspotTimeoutTask: Task<Void, Never>?
    /// 眼镜已开启、尚未关闭的热点；非 nil 时同步收尾必须关闭它并恢复本机网络
    private var activeHotspot: GlassesHotspot?
    private enum PhotoAskOutcome {
        case image(Data)
        case timeout
        case disconnected
        case cancelled
    }

    private var pendingPhotoAskContinuation: CheckedContinuation<PhotoAskOutcome, Never>?
    private var pendingVoiceImageExpectType3: Bool = true
    private var photoAskRequestId: UUID?
    private var photoAskTimeoutTask: Task<Void, Never>?
    internal var bluetoothHdTimeoutSeconds: TimeInterval = 12
    private var translateStartGen: UInt64 = 0
    private var isStartingTranslate = false
    private var videoChatStartGen: UInt64 = 0
    private var mediaSyncTask: Task<Void, Never>?
    /// 最近一轮同步（含恢复 Wi-Fi 的收尾），取消后仍保留，供下一轮排队等待
    private var lastMediaSyncTask: Task<Void, Never>?
    private var lastMediaSyncGeneration: UInt64 = 0
    private var mediaSyncGeneration: UInt64 = 0
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // AI 蓝牙通道图片重组缓冲：预览图 (type 3/4) 与高清原图 (type 9/11) 独立隔离，避免眼镜穿插的 type 5/10 元数据包清空正在接收的 JPEG
    private var aiPreviewBuffer = Data()
    private var aiPreviewTotal = 0
    private var aiPreviewChunkCount = 0
    private var aiHdBuffer = Data()
    private var aiHdTotal = 0
    private var aiHdChunkCount = 0
    internal var onTestAiImageDelivered: ((Data) -> Void)?

    public init(
        phoneModel: String,
        defaults: UserDefaults = .standard,
        secretStore: SecretStore = KeychainSecretStore(),
        mediaStore: LocalMediaStore? = nil,
        aiHistoryStore: AiHistoryStore? = nil,
        mediaSyncPort: Int = 8080,
        hotspotConnector: HotspotConnector = SystemHotspotConnector()
    ) {
        self.phoneModel = phoneModel
        self.defaults = defaults
        self.secretStore = secretStore
        self.mediaStore = mediaStore ?? LocalMediaStore()
        self.aiHistoryStore = aiHistoryStore ?? AiHistoryStore()
        self.mediaSyncPort = mediaSyncPort
        self.hotspotConnector = hotspotConnector
        self.cloud = XiaomiCloud(defaults: defaults, secretStore: secretStore)
        self.envApiKey = ProcessInfo.processInfo.environment["GEMINI_API_KEY"] ?? ""

        self.selectedAddress = defaults.string(forKey: "glasses_mac") ?? ""
        self.blePeripheralId = defaults.string(forKey: "glasses_ble_peripheral_id") ?? ""
        self.wifiSsid = defaults.string(forKey: "wifi_ssid") ?? ""
        self.translateTarget = defaults.string(forKey: "translate_target") ?? "Chinese"
        self.customRtmpUrl = defaults.string(forKey: "custom_rtmp_url") ?? ""
        self.cloudAccount = defaults.string(forKey: "cloud_user") ?? ""
        self.cloudLoggedInUserId = self.cloud.savedUserId ?? ""
        self.aiTurns = self.aiHistoryStore.load()
        self.localMedia = self.mediaStore.listLocalMedia()

        // 敏感项优先从 Keychain 读取；如发现旧版本明文遗留在 UserDefaults，仅当写入 Keychain 成功后才删除旧键
        if let legacyToken = defaults.string(forKey: "glasses_token"), !legacyToken.isEmpty {
            if secretStore.save(legacyToken, account: "glasses_encrypt_key") {
                defaults.removeObject(forKey: "glasses_token")
            }
        }
        self.encryptKeyHex = secretStore.load(account: "glasses_encrypt_key") ?? ""

        if let legacyWifiPwd = defaults.string(forKey: "wifi_pwd"), !legacyWifiPwd.isEmpty {
            if secretStore.save(legacyWifiPwd, account: "glasses_wifi_password") {
                defaults.removeObject(forKey: "wifi_pwd")
            }
        }
        self.wifiPassword = secretStore.load(account: "glasses_wifi_password") ?? ""

        // 读取保存的非敏感 AI 配置 + Keychain 中的 API Key；若未存 Key 则仅在内存使用环境变量 GEMINI_API_KEY
        var loadedAi = AiSettingsConfig()
        if let saved = defaults.data(forKey: "ai_settings_json"),
           var decoded = try? JSONDecoder().decode(AiSettingsConfig.self, from: saved) {
            if !decoded.apiKey.isEmpty {
                if secretStore.save(decoded.apiKey, account: "gemini_api_key") {
                    decoded.apiKey = ""
                    if let cleanData = try? JSONEncoder().encode(decoded) {
                        defaults.set(cleanData, forKey: "ai_settings_json")
                    }
                }
            }
            loadedAi = decoded
        }
        let savedKey = secretStore.load(account: "gemini_api_key") ?? ""
        loadedAi.apiKey = savedKey.isEmpty ? envApiKey : savedKey
        self.aiSettings = loadedAi

        if let did = defaults.string(forKey: "mis_did"), !did.isEmpty {
            GlassesCommands.misDid = did
        }

        let router = self.sessionRouter
        self.assistant = AiAssistant(
            sendToGlasses: { packet in
                router.send(packet)
            },
            log: { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            },
            onPhase: { [weak self] phase in
                Task { @MainActor in self?.aiPhase = phase }
            },
            onTurn: { [weak self] record in
                Task { @MainActor in
                    guard let self else { return }
                    self.aiTurns.insert(record, at: 0)
                    if self.aiTurns.count > 100 { self.aiTurns.removeLast() }
                    self.aiHistoryStore.save(self.aiTurns)
                }
            }
        )

        self.liveTranslator = LiveTranslator(
            sendToGlasses: { packet in router.send(packet) },
            onLog: { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            },
            onState: { [weak self] snap in
                Task { @MainActor in self?.translate = snap }
            }
        )

        self.liveVideoChat = LiveVideoChat(
            sendToGlasses: { packet in
                router.send(packet)
            },
            log: { [weak self] line in
                Task { @MainActor in self?.appendLog(line) }
            },
            onSnapshot: { [weak self] snap in
                Task { @MainActor in
                    guard let self else { return }
                    self.videoChat = snap
                    if self.isStartingVideoChat {
                        self.isStartingVideoChat = false
                    }
                    if snap.phase == .idle {
                        self.previewState.image = nil
                        self.latestPreviewGeneration = 0
                    }
                }
            },
            onPreviewFrame: { [weak self] cg, gen in
                Task { @MainActor in
                    guard let self, self.videoChat.isActive, gen >= self.latestPreviewGeneration else { return }
                    self.latestPreviewGeneration = gen
                    self.previewState.image = cg
                }
            }
        )

        refreshLocalIps()
    }

    // MARK: - 连接控制

    public func connect(using link: BluetoothLink) {
        let cleanKey = encryptKeyHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tokenData = Proto.fromHex(cleanKey), tokenData.count >= 16 else {
            appendLog(L("encrypt_key 必须是至少 16 字节的合法十六进制字符串", "encrypt_key must be a valid hex string (at least 16 bytes)"))
            connectionState = .failed
            connectionDetail = L("密钥格式错误", "Invalid key format")
            return
        }

        disconnect()
        connectionGeneration &+= 1
        let gen = connectionGeneration

        activeLink = link
        switch link.transportKind {
        case .classicSPP:
            selectedAddress = link.address
        case .bleGatt:
            blePeripheralId = link.address
        }

        connectionState = .negotiating
        connectionDetail = L("正在建立蓝牙连接…", "Opening Bluetooth connection…")
        let channelTag = link.transportKind == .bleGatt ? "BLE GATT" : "Classic SPP"
        appendLog(L("正在通过 \(channelTag) 连接 \(link.displayName) (\(link.address))…", "Connecting via \(channelTag) to \(link.displayName) (\(link.address))…"))

        connectTask = Task { @MainActor [weak self, link] in
            guard let self else { return }
            let incomingRouter = LiveSessionRouter()
            let verboseHex = ProcessInfo.processInfo.environment["MIGLASS_VERBOSE_LOG"] == "1"
            do {
                try await link.open(
                    onBytes: { [weak self] bytes in
                        if verboseHex {
                            Task { @MainActor in self?.appendLog("BLE RX(\(bytes.count)B): \(Proto.hex(bytes.prefix(64)))") }
                        }
                        incomingRouter.receive(bytes)
                    },
                    onClosed: { [weak self] err in
                        Task { @MainActor in
                            guard let self, self.connectionGeneration == gen else { return }
                            self.appendLog(L("蓝牙连接已断开\(err.map { "：\($0.localizedDescription)" } ?? "")", "Bluetooth disconnected\(err.map { ": \($0.localizedDescription)" } ?? "")"))
                            self.teardownActiveFeaturesOnDisconnect(stopVideoChat: false)
                            self.session?.close()
                            self.session = nil
                            self.activeLink = nil
                            self.sessionRouter.update(session: nil, ready: false)
                            self.connectionState = .closed
                            self.connectionDetail = err?.localizedDescription ?? ""
                        }
                    }
                )

                guard !Task.isCancelled, self.connectionGeneration == gen else {
                    link.close()
                    return
                }

                // 在 link.open 完成后再读取 maxWriteChunkSize，确保 BLE 能拿到协商后的真实 ATT MTU；
                // BLE GATT (FE95 005F/005E) 直接跳过 SPP V1 探测帧，从 V2 L1 Start Config 开始握手，
                // 且 CompanionDevice.deviceType 必须报 1 (iOS)，否则 O95 固件会按 Android 处理在鉴权后立即踢断 BLE 等候 SPP！
                let isBle = link.transportKind == .bleGatt
                let wearSession = WearSession(
                    token: tokenData,
                    phoneModel: self.phoneModel,
                    sdkInt: isBle ? 18 : 34,
                    deviceType: isBle ? 1 : 0,
                    appCapability: isBle ? 0xFFFF_FFFF : nil,
                    mtu: link.maxWriteChunkSize,
                    skipV1Probe: isBle,
                    write: { [weak self, weak weakLink = link] data in
                        if verboseHex {
                            Task { @MainActor in self?.appendLog("BLE TX(\(data.count)B): \(Proto.hex(data.prefix(64)))") }
                        }
                        do {
                            try weakLink?.write(data)
                        } catch {
                            Task { @MainActor in
                                guard let self, self.connectionGeneration == gen else { return }
                                self.appendLog(L("蓝牙写入失败：\(error.localizedDescription)", "Bluetooth write failed: \(error.localizedDescription)"))
                            }
                        }
                    },
                    callbacks: WearSession.Callbacks(
                        onState: { [weak self] state, detail in
                            Task { @MainActor in
                                guard let self, self.connectionGeneration == gen else { return }
                                self.connectionDetail = detail
                                if state == .failed {
                                    // 先关闭并释放 session 与 activeLink，再触发 connectionState = .failed，
                                    // 确保外部重连监听器收到 .failed 时底层链路已完全释放，可直接挂起后台重连
                                    self.teardownActiveFeaturesOnDisconnect(stopVideoChat: false)
                                    self.session?.close()
                                    self.session = nil
                                    self.activeLink?.close()
                                    self.activeLink = nil
                                    self.sessionRouter.update(session: nil, ready: false)
                                    self.connectionState = .failed
                                    return
                                }
                                self.sessionRouter.update(session: self.session, ready: state == .ready)
                                self.connectionState = state
                                if state == .ready {
                                    self.session?.send(GlassesCommands.setSystemTime())
                                    self.session?.send(GlassesCommands.deviceStatus())
                                    self.session?.send(GlassesCommands.settings())
                                    self.session?.send(GlassesCommands.recordStatus())
                                    self.session?.send(GlassesCommands.mediaSyncList())
                                    self.session?.send(GlassesCommands.aivsStatus(voice: 0, tts: 0))
                                    self.appendLog(L("已同步时间并拉取眼镜状态、设置与媒体列表", "Synced time and requested status, settings & media list"))
                                    self.startAr1HealthProbe(generation: gen)
                                }
                            }
                        },
                        onLog: { [weak self] line in
                            Task { @MainActor in
                                guard let self, self.connectionGeneration == gen else { return }
                                self.appendLog(line)
                            }
                        },
                        onPacket: { [weak self] packet in
                            Task { @MainActor in
                                guard let self, self.connectionGeneration == gen else { return }
                                self.handlePacket(packet)
                            }
                        },
                        onMass: { [weak self] data in
                            Task { @MainActor in
                                guard let self, self.connectionGeneration == gen else { return }
                                self.handleMass(data)
                            }
                        },
                        onVoice: { [weak self] data in
                            Task { @MainActor in
                                guard let self, self.connectionGeneration == gen else { return }
                                self.handleVoice(data)
                            }
                        }
                    )
                )

                incomingRouter.update(session: wearSession, ready: true)
                self.session = wearSession
                self.sessionRouter.update(session: wearSession, ready: false)
                self.appendLog(L("底层链路已打开，开始 WearAuthV2 握手", "Link opened, starting WearAuthV2 handshake"))
                wearSession.start()
            } catch {
                guard self.connectionGeneration == gen else { return }
                self.appendLog(L("蓝牙打开失败：\(error.localizedDescription)", "Failed to open Bluetooth: \(error.localizedDescription)"))
                self.session?.close()
                self.session = nil
                self.activeLink?.close()
                self.activeLink = nil
                self.sessionRouter.update(session: nil, ready: false)
                self.connectionDetail = error.localizedDescription
                self.connectionState = .failed
            }
        }
    }

    public func forgetSavedGlasses() {
        disconnect()
        selectedAddress = ""
        blePeripheralId = ""
        batteryPercent = nil
        cameraStatusCode = nil
        settingsData = nil
        appendLog(L("已清除本机记忆的眼镜蓝牙信息", "Cleared saved glasses Bluetooth info"))
    }

    public func disconnect() {
        let shouldSendLiveStop = isConnected && videoChat.isActive
        let oldSession = session
        let oldLink = activeLink

        connectionGeneration &+= 1
        connectTask?.cancel()
        connectTask = nil
        session = nil
        activeLink = nil
        sessionRouter.update(session: nil, ready: false)
        teardownActiveFeaturesOnDisconnect(stopVideoChat: true)
        previewState.image = nil
        connectionState = .closed
        connectionDetail = ""

        // 若断开前正在推 RTMP，先等 liveStop 加密写出（最多等待 350ms），再关闭会话和蓝牙链路
        if shouldSendLiveStop, let oldSession {
            let closer = DisconnectTeardown(session: oldSession, link: oldLink)
            oldSession.send(GlassesCommands.liveStop()) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    closer.runOnce()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                closer.runOnce()
            }
        } else {
            oldSession?.close()
            oldLink?.close()
        }
    }

    // MARK: - 眼镜指令与设置

    public func sendCommand(_ command: GlassesCommands.Command) {
        guard isConnected else {
            appendLog(L("未连接眼镜，无法发送指令", "Not connected to glasses"))
            return
        }
        if command.key == "ai_wake" {
            triggerAiWake()
            return
        }
        session?.send(command.payload())
    }

    public func takePhoto() {
        guard isConnected else { return }
        session?.send(GlassesCommands.takePhoto())
    }

    public func toggleVideo() {
        guard isConnected else { return }
        session?.send(GlassesCommands.toggleVideo())
    }

    public func toggleAudioRecording() {
        guard isConnected else { return }
        session?.send(GlassesCommands.record(start: !isAudioRecording))
    }

    // MARK: - 相册、蓝牙缩略图与 Wi-Fi 本地全量同步

    public func refreshLocalMedia() {
        localMedia = mediaStore.listLocalMedia()
    }

    public func thumbnailURL(for id: String) -> URL? {
        mediaStore.hasThumbnail(for: id) ? mediaStore.thumbnailURL(for: id) : nil
    }

    public func requestGlassesMediaList() {
        guard isConnected else { return }
        session?.send(GlassesCommands.mediaSummary())
        session?.send(GlassesCommands.mediaSyncList())
    }

    public func downloadThumbnails(ids: [String]? = nil) {
        guard isConnected else { return }
        let targets = ids ?? glassesMedia.map(\.id)
        for id in targets {
            if !mediaStore.hasThumbnail(for: id) && id != thumbCurrent && !thumbQueue.contains(id) {
                thumbQueue.append(id)
            }
        }
        thumbnailQueueCount = thumbQueue.count
        nextThumbnail()
    }

    public func cancelMediaSync() {
        mediaSyncGeneration &+= 1
        mediaSyncTask?.cancel()
        mediaSyncTask = nil
        finishHotspotWait(.cancelled)
        isSyncingMedia = false
        mediaSyncFailed = false
        mediaSyncStatus = L("已取消同步", "Sync cancelled")
    }

    /// 同步仍在进行，或已取消但还在恢复本机网络
    public var hasPendingMediaSyncWork: Bool { isSyncingMedia || lastMediaSyncTask != nil }

    /// 取消同步并等到眼镜热点关闭、本机网络恢复后才返回（供 App 退出前调用）
    public func cancelMediaSyncAndRestoreNetwork() async {
        cancelMediaSync()
        await lastMediaSyncTask?.value
    }

    private static func isCancelledError(_ error: Swift.Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// 同步眼镜上的全部照片、视频和录音到本地文件夹（绝不删除眼镜原件）。
    /// 流程对齐官方 App 的 AP 通道：蓝牙发 System 88 让眼镜自建热点 → 本机临时加入 → 从网关 :8080 下载 → 关闭热点并恢复原 Wi-Fi。
    /// directIp 仅用于已能直接访问媒体服务的场景，此时不切换网络。
    public func syncMediaFromGlasses(directIp: String? = nil) {
        guard !isSyncingMedia else { return }
        guard !isBluetoothSnapping && !aiPhotoBusy && aiPhase == .idle && !liveTranslator.isActive && !isStartingTranslate && !videoChat.isActive && !isStartingVideoChat && !isCustomStreaming else {
            mediaSyncFailed = true
            mediaSyncStatus = L("当前正在语音助手、同传、视频对话、推流或蓝牙快拍，请先结束后再同步媒体", "Stop AI assistant, translation, video chat, streaming, or Bluetooth snap before syncing")
            appendLog(mediaSyncStatus)
            return
        }
        mediaSyncGeneration &+= 1
        let syncGen = mediaSyncGeneration
        finishPhotoAskWait(.cancelled)
        isSyncingMedia = true
        mediaSyncFailed = false
        mediaSyncProgress = 0

        lastMediaSyncGeneration = syncGen
        let previous = lastMediaSyncTask
        let task = Task { @MainActor [weak self] in
            // 上一轮取消后可能还在恢复 Wi-Fi，两轮不能同时切换网络
            await previous?.value
            guard let self else { return }
            await self.runMediaSync(directIp: directIp, syncGen: syncGen)
            await self.closeGlassesHotspot(syncGen: syncGen)
            // 仅清理属于当前代次的任务状态，避免旧任务延迟退出覆盖新同步任务
            if self.mediaSyncGeneration == syncGen {
                self.isSyncingMedia = false
                self.mediaSyncTask = nil
            }
            if self.lastMediaSyncGeneration == syncGen { self.lastMediaSyncTask = nil }
            self.refreshLocalMedia()
        }
        mediaSyncTask = task
        lastMediaSyncTask = task
    }

    private func runMediaSync(directIp: String?, syncGen: UInt64) async {
        let port = mediaSyncPort
        do {
            let (targetIp, remoteList) = try await self.openMediaServer(directIp: directIp, syncGen: syncGen)
            try Task.checkCancellation()
            guard self.mediaSyncGeneration == syncGen else { return }
            self.appendLog(L("媒体服务返回 \(remoteList.count) 个条目", "Media server listed \(remoteList.count) item(s)"))

            var queue: [(entry: MediaSyncClient.RemoteFile, download: MediaSyncClient.RemoteFile, saveName: String)] = []
            var alreadyCount = 0
            var skippedCount = 0
            var failedCount = 0
            for item in remoteList {
                try Task.checkCancellation()
                if item.isPlain {
                    let name = item.name
                    if self.mediaStore.exists(name: name) {
                        alreadyCount += 1
                    } else {
                        queue.append((item, item, name))
                    }
                } else {
                    do {
                        let children = try await MediaSyncClient.listFolder(ip: targetIp, folder: item, port: port)
                        if let pick = MediaSyncClient.pickFromFolder(item, children: children) {
                            if self.mediaStore.exists(name: pick.saveName) {
                                alreadyCount += 1
                            } else {
                                queue.append((item, pick.file, pick.saveName))
                            }
                        } else {
                            skippedCount += 1
                        }
                    } catch {
                        if Self.isCancelledError(error) { throw CancellationError() }
                        failedCount += 1
                        self.appendLog(L("读取媒体目录失败（\(item.name)）：\(error.localizedDescription)", "Failed to list media folder (\(item.name)): \(error.localizedDescription)"))
                    }
                }
            }

            if queue.isEmpty {
                guard self.mediaSyncGeneration == syncGen else { return }
                self.mediaSyncProgress = 1.0
                self.mediaSyncFailed = failedCount > 0
                if failedCount > 0 {
                    self.mediaSyncStatus = L(
                        "同步未完成：已有 \(alreadyCount) 个，\(failedCount) 个目录读取失败",
                        "Sync incomplete: \(alreadyCount) existing, \(failedCount) folder(s) failed"
                    )
                } else {
                    self.mediaSyncStatus = L(
                        "已是最新：本地已有 \(alreadyCount) 个文件\(skippedCount > 0 ? "，跳过 \(skippedCount) 个未知包" : "")",
                        "Up to date: \(alreadyCount) file(s) synced\(skippedCount > 0 ? ", skipped \(skippedCount) unsupported bundle(s)" : "")"
                    )
                }
                return
            }

            var saved = 0
            let totalFiles = queue.count
            for (idx, job) in queue.enumerated() {
                try Task.checkCancellation()
                guard self.mediaSyncGeneration == syncGen else { return }
                let dest = self.mediaStore.mediaURL(for: job.saveName)
                let totalMB = max(1, job.download.size / 1_000_000)
                self.mediaSyncStatus = L("正在下载 (\(idx + 1)/\(totalFiles))：\(job.saveName)…", "Downloading (\(idx + 1)/\(totalFiles)): \(job.saveName)…")
                do {
                    try await MediaSyncClient.download(ip: targetIp, file: job.download, destURL: dest, port: port) { [weak self] bytes in
                        let frac = (Double(idx) + (job.download.size > 0 ? min(1.0, Double(bytes) / Double(job.download.size)) : 0.5)) / Double(totalFiles)
                        Task { @MainActor in
                            guard let self, self.mediaSyncGeneration == syncGen else { return }
                            self.mediaSyncProgress = frac
                            if job.download.size >= 2_000_000 {
                                self.mediaSyncStatus = L(
                                    "正在下载 (\(idx + 1)/\(totalFiles))：\(job.saveName) (\(bytes / 1_000_000)/\(totalMB) MB)",
                                    "Downloading (\(idx + 1)/\(totalFiles)): \(job.saveName) (\(bytes / 1_000_000)/\(totalMB) MB)"
                                )
                            }
                        }
                    }
                    self.mediaStore.setCreationDate(job.entry.fileAdded, for: dest)
                    saved += 1
                    self.mediaSyncProgress = Double(idx + 1) / Double(totalFiles)
                    self.refreshLocalMedia()
                    self.appendLog(L("已同步到本地：\(job.saveName)", "Synced locally: \(job.saveName)"))
                } catch {
                    if Self.isCancelledError(error) || Task.isCancelled {
                        throw CancellationError()
                    }
                    // 单文件失败不阻断后续文件，对齐 Android MediaSync
                    failedCount += 1
                    self.mediaSyncProgress = Double(idx + 1) / Double(totalFiles)
                    self.appendLog(L("下载跳过（\(job.saveName)）：\(error.localizedDescription)", "Download failed (\(job.saveName)): \(error.localizedDescription)"))
                }
            }

            guard self.mediaSyncGeneration == syncGen else { return }
            self.mediaSyncFailed = (failedCount > 0 && saved == 0)
            if failedCount > 0 {
                self.mediaSyncStatus = L(
                    "同步完成：新增 \(saved) 个，已有 \(alreadyCount) 个，失败 \(failedCount) 个（未删除眼镜原件）",
                    "Sync finished: \(saved) new, \(alreadyCount) existing, \(failedCount) failed (originals kept)"
                )
            } else {
                self.mediaSyncStatus = L(
                    "同步完成：新增 \(saved) 个文件，已有 \(alreadyCount) 个（未删除眼镜原件）",
                    "Sync complete: \(saved) new, \(alreadyCount) existing (originals kept on glasses)"
                )
            }
        } catch {
            guard self.mediaSyncGeneration == syncGen else { return }
            if Self.isCancelledError(error) || Task.isCancelled {
                self.mediaSyncFailed = false
                self.mediaSyncStatus = L("已取消同步", "Sync cancelled")
            } else {
                self.mediaSyncFailed = true
                self.mediaSyncStatus = L("同步失败：\(error.localizedDescription)", "Sync failed: \(error.localizedDescription)")
                self.appendLog(L("媒体同步失败：\(error.localizedDescription)", "Media sync error: \(error.localizedDescription)"))
            }
        }
    }

    public func cropLocalMedia(_ item: LocalMediaItem, spec: CropSpec) async throws -> URL {
        let outURL: URL
        switch item.kind {
        case .photo:
            outURL = try await MediaCropper.cropPhoto(sourceURL: item.url, spec: spec)
        case .video:
            outURL = try await MediaCropper.cropVideo(sourceURL: item.url, spec: spec)
        case .audio:
            throw MediaCropper.Error.nothingToCrop
        }
        refreshLocalMedia()
        appendLog(L("已裁剪另存：\(outURL.lastPathComponent)", "Saved cropped copy: \(outURL.lastPathComponent)"))
        return outURL
    }

    private func syncError(_ message: String) -> NSError {
        NSError(domain: "MediaSync", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func openMediaServer(directIp: String?, syncGen: UInt64) async throws -> (ip: String, files: [MediaSyncClient.RemoteFile]) {
        try Task.checkCancellation()
        let port = mediaSyncPort
        let direct = (directIp ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !direct.isEmpty {
            mediaSyncStatus = L("正在读取眼镜媒体列表（\(direct):\(port)）…", "Listing files on glasses (\(direct):\(port))…")
            return (direct, try await MediaSyncClient.listFiles(ip: direct, port: port))
        }

        guard isConnected else {
            throw syncError(L("眼镜未连接，请先连接眼镜", "Glasses not connected. Connect them first"))
        }
        guard !videoChat.isActive && !isCustomStreaming else {
            throw syncError(L("实时视频正在使用眼镜 Wi-Fi，请先停止后再同步", "Live video is using the glasses Wi-Fi. Stop it before syncing"))
        }

        mediaSyncStatus = L("正在通过蓝牙唤醒眼镜热点…", "Waking the glasses hotspot over Bluetooth…")
        let hotspot = try await requestGlassesHotspot()
        try Task.checkCancellation()

        mediaSyncStatus = L("正在临时切换到眼镜热点「\(hotspot.ssid)」…", "Temporarily joining glasses hotspot \"\(hotspot.ssid)\"…")
        try await hotspotConnector.join(hotspot)
        try Task.checkCancellation()
        appendLog(L("已加入眼镜热点，媒体服务 \(hotspot.gateway):\(port)", "Joined glasses hotspot, media server \(hotspot.gateway):\(port)"))
        mediaSyncStatus = L("正在读取眼镜媒体列表…", "Listing files on glasses…")

        // 刚拿到地址时路由与眼镜 HTTP 服务可能还没就绪
        var lastError: Swift.Error = URLError(.cannotConnectToHost)
        for attempt in 0..<8 {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            do {
                return (hotspot.gateway, try await MediaSyncClient.listFiles(ip: hotspot.gateway, port: port))
            } catch {
                if Self.isCancelledError(error) || Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        throw lastError
    }

    /// 发送 System 88 并等待热点信息；官方 App 同样会在无应答时重发，并对尚未分配的网关 0.0.0.0 重试 3 次
    private func requestGlassesHotspot() async throws -> GlassesHotspot {
        var timeouts = 0
        for _ in 0..<4 {
            try Task.checkCancellation()
            switch await waitForHotspotReply() {
            case .cancelled:
                throw CancellationError()
            case .disconnected:
                throw syncError(L("眼镜蓝牙已断开，请重新连接后再同步", "Glasses disconnected. Reconnect and try again"))
            case .timeout:
                timeouts += 1
                if timeouts >= 2 {
                    throw syncError(L("眼镜没有响应开启热点的请求，请确认眼镜已展开后重试", "Glasses did not respond to the hotspot request. Unfold them and try again"))
                }
            case .result(let code, let hotspot):
                guard code == 0 else {
                    let reason = GlassesEvents.wifiApCodes[code] ?? "code=\(code)"
                    throw syncError(L("眼镜无法开启热点：\(reason)", "Glasses could not start the hotspot: \(reason)"))
                }
                // 热点已经开了就先登记，之后无论失败还是取消，收尾都会关掉它
                if let hotspot { activeHotspot = hotspot }
                if let hotspot, !hotspot.ssid.isEmpty, !hotspot.gateway.isEmpty, hotspot.gateway != "0.0.0.0" {
                    return hotspot
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
        throw syncError(L("眼镜热点未能就绪，请稍后重试", "Glasses hotspot did not become ready. Try again later"))
    }

    private func waitForHotspotReply() async -> HotspotReply {
        let reqId = UUID()
        let timeoutSec = hotspotReplyTimeoutSeconds
        return await withCheckedContinuation { (cont: CheckedContinuation<HotspotReply, Never>) in
            finishHotspotWait(.cancelled)
            guard isConnected, let session else {
                cont.resume(returning: .disconnected)
                return
            }
            hotspotRequestId = reqId
            hotspotContinuation = cont
            session.send(GlassesCommands.enableWifiAp())
            hotspotTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSec))
                guard let self, self.hotspotRequestId == reqId else { return }
                self.finishHotspotWait(.timeout)
            }
        }
    }

    private func finishHotspotWait(_ reply: HotspotReply) {
        hotspotTimeoutTask?.cancel()
        hotspotTimeoutTask = nil
        hotspotRequestId = nil
        if let pending = hotspotContinuation {
            hotspotContinuation = nil
            pending.resume(returning: reply)
        }
    }

    /// 同步收尾：关闭眼镜热点并恢复本机原来的网络。成功、失败、取消都会走到这里
    private func closeGlassesHotspot(syncGen: UInt64) async {
        guard let hotspot = activeHotspot else { return }
        activeHotspot = nil
        let finalStatus = mediaSyncStatus
        if mediaSyncGeneration == syncGen {
            mediaSyncStatus = L("正在恢复本机网络…", "Restoring your network…")
        }
        session?.send(GlassesCommands.disableWifiAp(hotspot))
        // 当前任务可能已被取消；放进独立任务，恢复过程中的等待才不会被立刻打断
        let connector = hotspotConnector
        let restored = await Task { await connector.leave(hotspot) }.value
        appendLog(restored
            ? L("已关闭眼镜热点并恢复本机网络", "Glasses hotspot closed, network restored")
            : L("眼镜热点已关闭，但本机 Wi-Fi 未自动恢复，请手动重连", "Glasses hotspot closed, but Wi-Fi did not reconnect. Please rejoin manually"))
        if mediaSyncGeneration == syncGen {
            mediaSyncStatus = restored ? finalStatus : finalStatus + L("（请手动重连 Wi-Fi）", " (rejoin Wi-Fi manually)")
        }
        // iOS/macOS 切回原 Wi-Fi 后需要 1-3 秒重新拿到局域网 IP，异步刷新以便视频对话立即可用
        Task { @MainActor [weak self] in
            for delayMs in [800, 2000, 4000] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self else { return }
                self.refreshLocalIps()
                if !self.selectedLocalIp.isEmpty { break }
            }
        }
    }

    private func finishPhotoAskWait(_ outcome: PhotoAskOutcome) {
        photoAskTimeoutTask?.cancel()
        photoAskTimeoutTask = nil
        photoAskRequestId = nil
        if let pending = pendingPhotoAskContinuation {
            pendingPhotoAskContinuation = nil
            pending.resume(returning: outcome)
        }
    }

    private func teardownActiveFeaturesOnDisconnect(stopVideoChat: Bool) {
        translateStartGen &+= 1
        isStartingTranslate = false
        videoChatStartGen &+= 1
        isStartingVideoChat = false
        if stopVideoChat {
            liveVideoChat.stop()
        } else {
            liveVideoChat.onDisconnected()
        }
        liveTranslator.onDisconnected()
        assistant.onDisconnected()
        finishHotspotWait(.disconnected)
        finishPhotoAskWait(.disconnected)
        resetThumbnailQueue()
        resetAiImageBuffer()
        isCustomStreaming = false
        isAudioRecording = false
        ar1ProbeTask?.cancel()
        ar1ProbeTask = nil
        sawSystemReplyThisSession = false
        isAr1ChannelResponsive = false
        isAr1ChannelSuspectedOccupied = false
    }

    private func startAr1HealthProbe(generation gen: UInt64) {
        ar1ProbeTask?.cancel()
        sawSystemReplyThisSession = false
        isAr1ChannelResponsive = false
        isAr1ChannelSuspectedOccupied = false
        let initialDelay = max(0.05, ar1ProbeInitialDelaySeconds)
        let followupDelay = max(0.05, ar1ProbeFollowupDelaySeconds)
        ar1ProbeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(initialDelay))
            } catch {
                return
            }
            guard let self, self.connectionGeneration == gen, self.isConnected, !self.isAr1ChannelResponsive else { return }
            // 先补发一次轻量媒体统计探测，排除 AR1 刚唤醒慢半拍
            self.session?.send(GlassesCommands.mediaSummary())
            do {
                try await Task.sleep(for: .seconds(followupDelay))
            } catch {
                return
            }
            guard self.connectionGeneration == gen,
                  self.isConnected,
                  !self.isAr1ChannelResponsive,
                  self.sawSystemReplyThisSession else {
                return
            }
            self.isAr1ChannelSuspectedOccupied = true
            self.appendLog(L(
                "检测到眼镜小核响应正常，但拍照/媒体/AI 通道无回包，疑似另一台设备正在后台占用眼镜 BLE",
                "Glasses low-power core responded, but photo/media/AI channel is silent — another device may hold BLE in background"
            ))
        }
    }

    private func nextThumbnail() {
        if let current = thumbCurrent {
            let elapsed = Date().timeIntervalSince(thumbStartedAt)
            if elapsed < thumbTimeoutSeconds {
                scheduleThumbnailWatchdog(for: current, delay: max(0.2, thumbTimeoutSeconds - elapsed + 0.1))
                return
            }
            appendLog(L("缩略图拉取超时：\(current)", "Thumbnail timed out: \(current)"))
        }
        guard isConnected, let nextId = thumbQueue.first else {
            thumbCurrent = nil
            downloadingThumbnailId = nil
            thumbnailQueueCount = thumbQueue.count
            thumbWatchdogTask?.cancel()
            thumbWatchdogTask = nil
            return
        }
        thumbQueue.removeFirst()
        thumbCurrent = nextId
        downloadingThumbnailId = nextId
        thumbnailQueueCount = thumbQueue.count
        thumbStartedAt = Date()
        appendLog(L("拉取蓝牙缩略图：\(nextId)", "Requesting thumbnail: \(nextId)"))
        session?.send(GlassesCommands.requestThumbnails([nextId]))
        scheduleThumbnailWatchdog(for: nextId, delay: thumbTimeoutSeconds + 0.5)
    }

    private func scheduleThumbnailWatchdog(for id: String, delay: TimeInterval) {
        thumbWatchdogTask?.cancel()
        thumbWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.thumbCurrent == id else { return }
            self.nextThumbnail()
        }
    }

    private func handleMass(_ data: Data) {
        thumbStartedAt = Date()
        if let current = thumbCurrent {
            // 每收到一个新分片就顺延看门狗，避免中途卡死后看门狗不再重排
            scheduleThumbnailWatchdog(for: current, delay: thumbTimeoutSeconds + 0.5)
        }
        guard let file = massReceiver.feed(data) else { return }
        let saveId = file.id.isEmpty ? (thumbCurrent ?? "thumb_\(Int(Date().timeIntervalSince1970))") : file.id
        appendLog(L(
            "收到缩略图 \(saveId)（\(file.content.count) B，CRC=\(file.crcOk ? "OK" : "BAD")）",
            "Thumbnail received \(saveId) (\(file.content.count) B, CRC=\(file.crcOk ? "OK" : "BAD"))"
        ))
        if file.crcOk && !file.content.isEmpty {
            _ = try? mediaStore.saveThumbnail(id: saveId, data: file.content)
            thumbnailRevision &+= 1
            session?.send(GlassesCommands.confirmThumbnail(saveId))
        }
        thumbWatchdogTask?.cancel()
        thumbWatchdogTask = nil
        thumbCurrent = nil
        downloadingThumbnailId = nil
        nextThumbnail()
    }

    /// 供单元测试向 Mass 通道注入分片
    internal func ingestMassForTesting(_ data: Data) {
        handleMass(data)
    }

    /// 供单元测试向控制通道注入解析包
    internal func ingestPacketForTesting(_ packet: Data) {
        handlePacket(packet)
    }

    private func resetThumbnailQueue() {
        thumbWatchdogTask?.cancel()
        thumbWatchdogTask = nil
        thumbQueue.removeAll()
        thumbCurrent = nil
        downloadingThumbnailId = nil
        thumbnailQueueCount = 0
        massReceiver.reset()
    }

    public func readSettings() {
        guard isConnected else { return }
        session?.send(GlassesCommands.settings())
    }

    public func writeSetting(group: GlassesSettings.Group, item: GlassesSettings.Item, value: Int64) {
        guard isConnected, let current = settingsData else { return }
        let updated = GlassesSettings.set(current, group: group, item: item, value: value)
        settingsData = updated
        session?.send(GlassesSettings.write(group: group, setting: updated))
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            self.readSettings()
        }
    }

    public func sendWifiToGlasses() {
        guard isConnected else {
            wifiStatus = L("请先连接眼镜", "Connect glasses first")
            return
        }
        let ssid = wifiSsid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else {
            wifiStatus = L("请输入 Wi-Fi 名称", "Please enter a Wi-Fi SSID")
            return
        }
        wifiStatus = L("正在下发 Wi-Fi（\(ssid)）…", "Sending Wi-Fi (\(ssid))…")
        session?.send(GlassesCommands.addWifi(ssid: ssid, password: wifiPassword))
    }

    public func refreshLocalIps() {
        localIps = NetworkAddresses.localIPv4Addresses()
        if selectedLocalIp.isEmpty || !localIps.contains(where: { $0.ip == selectedLocalIp }) {
            selectedLocalIp = localIps.first?.ip ?? ""
        }
    }

    // MARK: - 实时视频对话与语音助手

    public func startVideoChat(
        previewOnly: Bool = false,
        resolution: Int = 1,
        fps: Int = 15,
        beforeStartLive: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard !videoChat.isActive, !liveVideoChat.isActive else { return }
        guard !isSyncingMedia else {
            appendLog(L("媒体同步正在使用眼镜 Wi-Fi，请等待同步完成后再开始视频", "Media sync is using the glasses Wi-Fi. Wait for it to finish before starting video"))
            return
        }
        refreshLocalIps()
        translateStartGen &+= 1
        isStartingTranslate = false
        videoChatStartGen &+= 1
        isStartingVideoChat = true
        let gen = videoChatStartGen
        let localIpSnapshot = selectedLocalIp
        let settingsSnapshot = aiSettings
        finishPhotoAskWait(.cancelled)

        // 先等语音助手与同传（含各自 PcmAudioPlayer）彻底停稳，再配置视频音频路由并启动视频对话，
        // 避免切路由时触发旧播放器重设 .playback 或让同传页误关音频会话
        let group = DispatchGroup()
        group.enter()
        assistant.stop(deactivateAudioSession: previewOnly) { group.leave() }
        group.enter()
        liveTranslator.stop(deactivateAudioSession: previewOnly) { group.leave() }
        group.notify(queue: .main) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.videoChatStartGen == gen, !self.isSyncingMedia else { return }
                guard !self.liveVideoChat.isActive else {
                    self.isStartingVideoChat = false
                    return
                }
                beforeStartLive?()
                self.liveVideoChat.start(
                    localIp: localIpSnapshot,
                    settings: settingsSnapshot,
                    previewOnly: previewOnly,
                    resolution: resolution,
                    fps: fps
                )
            }
        }
    }

    public func startCustomRtmpStream(url: String, resolution: Int = 2, fps: Int = 30) {
        guard isConnected, !isSyncingMedia, !isBluetoothSnapping, !aiPhotoBusy, aiPhase == .idle, !liveTranslator.isActive, !isStartingTranslate, !videoChat.isActive, !isStartingVideoChat else {
            appendLog(L("当前正在同步媒体、蓝牙快拍、语音助手、同传或视频对话，请先结束后再开始自定义推流", "Stop sync, Bluetooth capture, AI assistant, translation, or video chat before custom streaming"))
            return
        }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("rtmp://") || trimmed.hasPrefix("rtmps://") else {
            appendLog(L("推流地址必须以 rtmp:// 或 rtmps:// 开头", "Stream URL must start with rtmp:// or rtmps://"))
            return
        }
        customRtmpUrl = trimmed
        isCustomStreaming = true
        session?.send(GlassesCommands.liveStart(url: trimmed, resolution: resolution, fps: fps))
        appendLog(L("已通知眼镜推流到自定义地址：\(trimmed)", "Signaled glasses to push RTMP to \(trimmed)"))
    }

    public func stopCustomRtmpStream() {
        isCustomStreaming = false
        guard isConnected else { return }
        session?.send(GlassesCommands.liveStop())
    }

    // MARK: - 实时同声传译 & 独立 AI 拍照问答

    public func startTranslate() {
        guard isConnected else { return }
        videoChatStartGen &+= 1
        isStartingVideoChat = false
        translateStartGen &+= 1
        isStartingTranslate = true
        let gen = translateStartGen
        let target = translateTarget
        let settings = aiSettings
        finishPhotoAskWait(.cancelled)
        // 等待语音助手和视频对话在其各自队列真正发完 STOP_CAPTURE / LIVE_STOP 后，再发送 translateRecord(start)，彻底杜绝乱序
        assistant.stop { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.translateStartGen == gen, self.isConnected else { return }
                let launch: @Sendable () -> Void = { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.translateStartGen == gen, self.isConnected else { return }
                        self.liveTranslator.start(targetLanguage: target, settings: settings)
                        self.isStartingTranslate = false
                    }
                }
                if self.videoChat.isActive {
                    self.liveVideoChat.stop(completion: launch)
                } else {
                    launch()
                }
            }
        }
    }

    public func stopTranslate() {
        translateStartGen &+= 1
        isStartingTranslate = false
        liveTranslator.stop()
    }

    public func clearAiHistory() {
        aiTurns.removeAll()
        aiHistoryStore.clear()
    }

    private func waitForVoiceImage(cmd: Int, expectType3: Bool, timeout: TimeInterval, retryOnSilent: Bool = false) async -> PhotoAskOutcome {
        let reqId = UUID()
        return await withCheckedContinuation { cont in
            self.finishPhotoAskWait(.cancelled)
            self.resetAiImageBuffer()
            self.photoAskRequestId = reqId
            self.pendingVoiceImageExpectType3 = expectType3
            self.pendingPhotoAskContinuation = cont
            self.session?.send(GlassesCommands.aivsMultiModal(cmd: cmd))
            self.photoAskTimeoutTask = Task { @MainActor [weak self] in
                if retryOnSilent && cmd == 1 && timeout >= 2.0 {
                    // 若前半段未收到任何图片分片，先用 STOP_MM_IMG + AivsStatus(standby/thinking) 软唤醒一次 AIVS 状态机后重发 START_MM_IMG
                    let firstWait = min(5.0, timeout * 0.45)
                    try? await Task.sleep(for: .seconds(firstWait))
                    guard let self, !Task.isCancelled, self.photoAskRequestId == reqId else { return }
                    if self.aiPreviewChunkCount == 0 && self.isConnected {
                        self.appendLog(L("蓝牙快拍等待无响应，正在重置 AIVS 状态并重试…", "No image packet yet; resetting AIVS state and retrying…"))
                        self.session?.send(GlassesCommands.aivsMultiModal(cmd: 2))
                        self.session?.send(GlassesCommands.aivsStatus(voice: 3, tts: 2))
                        try? await Task.sleep(for: .milliseconds(300))
                        guard !Task.isCancelled, self.photoAskRequestId == reqId, self.isConnected else { return }
                        self.session?.send(GlassesCommands.aivsMultiModal(cmd: 1))
                    }
                    let remaining = max(0.5, timeout - firstWait - 0.3)
                    try? await Task.sleep(for: .seconds(remaining))
                } else {
                    try? await Task.sleep(for: .seconds(timeout))
                }
                guard let self, !Task.isCancelled, self.photoAskRequestId == reqId else { return }
                self.finishPhotoAskWait(.timeout)
            }
        }
    }

    private static func jpegPixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        return (w, h)
    }

    /// 蓝牙即拍即存（不切 Wi-Fi、全程不断网）：先蓝牙抓拍 576×432，再自动拉取同一张的 960×720 高清图并保存到本地相册
    public func quickSnapOverBluetooth() {
        guard isConnected, !isBluetoothSnapping, !aiPhotoBusy else { return }
        guard !isSyncingMedia && !isCustomStreaming && aiPhase == .idle && !liveTranslator.isActive && !isStartingTranslate && !videoChat.isActive && !isStartingVideoChat else {
            bluetoothSnapFailed = true
            bluetoothSnapStatus = L("当前正在同步媒体、视频对话、推流、同传或语音助手，请结束后再蓝牙快拍", "Busy with sync, video chat, streaming, translation, or voice assistant")
            appendLog(bluetoothSnapStatus)
            return
        }
        isBluetoothSnapping = true
        bluetoothSnapFailed = false
        bluetoothSnapStatus = L("正在蓝牙抓拍眼前画面（不断网）…", "Capturing over Bluetooth (staying online)…")
        let previewTimeout = bluetoothSnapTimeoutSeconds
        let hdTimeout = bluetoothHdTimeoutSeconds

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isBluetoothSnapping = false }
            self.appendLog(L("蓝牙快拍：正在抓拍眼前画面…", "Bluetooth Quick Snap: capturing preview…"))

            // 1. START_MM_IMG (cmd 1) -> 576×432 JPEG (type 3)；若前半段无分片自动重置 AIVS 状态重试一次
            let previewOutcome = await self.waitForVoiceImage(cmd: 1, expectType3: true, timeout: previewTimeout, retryOnSilent: true)
            let previewJpeg: Data
            switch previewOutcome {
            case .image(let data) where !data.isEmpty:
                previewJpeg = data
            case .cancelled:
                if self.isConnected {
                    self.session?.send(GlassesCommands.aivsMultiModal(cmd: 2))
                    self.session?.send(GlassesCommands.aivsStatus(voice: 0, tts: 0))
                }
                self.bluetoothSnapStatus = L("已取消蓝牙快拍", "Bluetooth snap cancelled")
                return
            case .disconnected:
                self.bluetoothSnapFailed = true
                self.bluetoothSnapStatus = L("眼镜连接已断开，蓝牙快拍取消", "Glasses disconnected; Bluetooth snap cancelled")
                return
            default:
                let gotChunks = self.aiPreviewChunkCount
                let gotBytes = self.aiPreviewBuffer.count
                let expBytes = self.aiPreviewTotal
                if self.isConnected {
                    self.session?.send(GlassesCommands.aivsMultiModal(cmd: 2))
                    self.session?.send(GlassesCommands.aivsStatus(voice: 0, tts: 0))
                }
                self.bluetoothSnapFailed = true
                self.bluetoothSnapStatus = L("蓝牙快拍超时，请确认眼镜已佩戴且未处于休眠/占用状态", "Bluetooth snap timed out. Ensure glasses are worn and idle")
                self.appendLog("\(self.bluetoothSnapStatus) (chunks=\(gotChunks), \(gotBytes)/\(expBytes) B)")
                return
            }

            // 2. START_ORI_IMG (cmd 3) -> 拉取同一张的 960×720 原图（不重新拍，超时则优雅降级保存 576×432）
            self.bluetoothSnapStatus = L("已拍到画面，正在蓝牙拉取 960×720 清晰图…", "Captured; fetching 960×720 HD image over Bluetooth…")
            let hdOutcome = await self.waitForVoiceImage(cmd: 3, expectType3: false, timeout: hdTimeout)
            if case .timeout = hdOutcome {
                self.appendLog("HD 原图拉取超时（chunks=\(self.aiHdChunkCount), \(self.aiHdBuffer.count)/\(self.aiHdTotal) B），降级保存 576×432")
            }

            // 仅发送已真机验证的 STOP_MM_IMG (2) 与 AivsStatus(idle)；不发送未经验证的 STOP_ORI_IMG (4) 以避免锁死 O95 后续多模态抓拍
            if self.isConnected {
                self.session?.send(GlassesCommands.aivsMultiModal(cmd: 2))
                self.session?.send(GlassesCommands.aivsStatus(voice: 0, tts: 0))
            }

            if case .cancelled = hdOutcome {
                self.bluetoothSnapStatus = L("已取消蓝牙快拍", "Bluetooth snap cancelled")
                return
            }

            let finalJpeg: Data
            let fallbackDims: String
            if case .image(let hdData) = hdOutcome, !hdData.isEmpty {
                finalJpeg = hdData
                fallbackDims = "960×720"
            } else {
                finalJpeg = previewJpeg
                fallbackDims = "576×432"
            }

            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd_HHmmss_SSS"
            let fileName = "BT_\(fmt.string(from: Date())).jpg"
            let dest = self.mediaStore.mediaURL(for: fileName)
            do {
                try finalJpeg.write(to: dest, options: .atomic)
                self.refreshLocalMedia()
                self.lastBluetoothSnapItem = self.localMedia.first(where: { $0.url == dest })
                    ?? LocalMediaItem(url: dest, fileName: fileName, kind: .photo, fileSize: Int64(finalJpeg.count), createdAt: Date())
                let dims: String
                if let px = Self.jpegPixelSize(finalJpeg) {
                    dims = "\(px.width)×\(px.height)"
                } else {
                    dims = fallbackDims
                }
                let kb = max(1, (finalJpeg.count + 512) / 1024)
                self.bluetoothSnapFailed = false
                self.bluetoothSnapStatus = L(
                    "蓝牙快拍已保存：\(fileName)（\(dims)，\(kb) KB，全程未断网）",
                    "Saved via Bluetooth: \(fileName) (\(dims), \(kb) KB, stayed online)"
                )
                self.appendLog(self.bluetoothSnapStatus)
            } catch {
                self.bluetoothSnapFailed = true
                self.bluetoothSnapStatus = L("保存蓝牙快拍失败：\(error.localizedDescription)", "Failed to save Bluetooth snap: \(error.localizedDescription)")
                self.appendLog(self.bluetoothSnapStatus)
            }
        }
    }

    /// 独立 AI 拍照识图：蓝牙抓取 576×432 小图 -> Gemini Vision 回答并写入持久化历史
    public func askPhotoQuestion(_ question: String) {
        guard isConnected, !aiPhotoBusy, !isBluetoothSnapping else { return }
        guard !isSyncingMedia && !isCustomStreaming && aiPhase == .idle && !liveTranslator.isActive && !isStartingTranslate && !videoChat.isActive && !isStartingVideoChat else {
            appendLog(L("语音助手、视频对话、推流、同传或媒体同步正在运行，请先结束后再拍照问答", "Voice assistant, video chat, streaming, sync or translator is busy; stop it before photo Q&A"))
            return
        }
        let key = aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            appendLog(L("请先配置 Gemini API Key", "Set Gemini API Key first"))
            return
        }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = q.isEmpty ? L("请简明描述我眼前看到的内容。", "Briefly describe what I am looking at.") : q
        aiPhotoBusy = true
        let timeoutSec = photoAskTimeoutSeconds
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.aiPhotoBusy = false }
            self.appendLog(L("AI 拍照问答：正在蓝牙抓拍眼前画面…", "AI Photo Ask: capturing Bluetooth preview…"))
            let outcome = await self.waitForVoiceImage(cmd: 1, expectType3: true, timeout: timeoutSec, retryOnSilent: true)
            // 无论抓拍成功、超时还是被取消，若仍在线则发 STOP_MM_IMG (cmd: 2) 与 AivsStatus(idle) 关闭眼镜闪灯并恢复空闲态
            if self.isConnected {
                self.session?.send(GlassesCommands.aivsMultiModal(cmd: 2))
                self.session?.send(GlassesCommands.aivsStatus(voice: 0, tts: 0))
            }
            let jpeg: Data
            switch outcome {
            case .image(let data) where !data.isEmpty:
                jpeg = data
            case .cancelled:
                return
            case .disconnected:
                let rec = AiTurnRecord(
                    timestamp: Date(),
                    question: prompt,
                    answer: "",
                    photoData: nil,
                    captured: false,
                    error: L("眼镜连接已断开，已取消抓拍", "Glasses disconnected; snapshot cancelled")
                )
                self.aiTurns.insert(rec, at: 0)
                if self.aiTurns.count > 100 { self.aiTurns.removeLast() }
                self.aiHistoryStore.save(self.aiTurns)
                return
            default:
                let rec = AiTurnRecord(
                    timestamp: Date(),
                    question: prompt,
                    answer: "",
                    photoData: nil,
                    captured: false,
                    error: L("蓝牙抓拍超时（8s），请确认已佩戴眼镜", "Bluetooth snapshot timed out (8s). Ensure glasses are worn")
                )
                self.aiTurns.insert(rec, at: 0)
                if self.aiTurns.count > 100 { self.aiTurns.removeLast() }
                self.aiHistoryStore.save(self.aiTurns)
                return
            }
            let visionModel = self.aiSettings.resolvedVisionModel
            let searchEnabled = self.aiSettings.googleSearch
            let sysPrompt = self.aiSettings.systemPrompt(base: "You are an AI assistant on smart glasses. Answer concisely based on the photo.")
            let handler = self.photoVisionHandler
            let result: (String, String?) = await {
                do {
                    let fullPrompt = "\(sysPrompt)\n\nQuestion: \(prompt)"
                    let ans: String
                    if let handler {
                        ans = try await handler(key, visionModel, jpeg, fullPrompt)
                    } else {
                        ans = try await GeminiVisionClient.ask(
                            apiKey: key,
                            model: visionModel,
                            jpeg: jpeg,
                            question: fullPrompt,
                            googleSearch: searchEnabled
                        )
                    }
                    return (ans, nil)
                } catch {
                    return ("", error.localizedDescription)
                }
            }()
            let rec = AiTurnRecord(
                timestamp: Date(),
                question: prompt,
                answer: result.0,
                photoData: jpeg,
                captured: true,
                error: result.1
            )
            self.aiTurns.insert(rec, at: 0)
            if self.aiTurns.count > 100 { self.aiTurns.removeLast() }
            self.aiHistoryStore.save(self.aiTurns)
        }
    }

    public func notifyVideoChatEnteredBackground() {
        guard videoChat.isActive else { return }
        liveVideoChat.enterBackground()
    }

    public func resumeVideoChatAfterForeground() {
        guard videoChat.isActive else { return }
        refreshLocalIps()
        liveVideoChat.resumeStreamAfterForeground(localIp: selectedLocalIp)
    }

    internal func simulateRtmpListenerFailureForTesting(_ reason: String) {
        liveVideoChat.simulateRtmpListenerFailureForTesting(reason)
    }

    internal var isLiveTranslatorActiveForTesting: Bool { liveTranslator.isActive }

    internal func simulateLiveStatusForTesting(code: Int64) {
        let summary = GlassesEvents.Event.liveStatus(code: code, rtspUrl: nil).summary
        liveVideoChat.onLiveStatus(code: code, summary: summary)
    }

    public func stopVideoChat() {
        videoChatStartGen &+= 1
        isStartingVideoChat = false
        liveVideoChat.stop()
        previewState.image = nil
    }

    public func sendVideoChatText(_ text: String) -> Bool {
        guard videoChat.phase == .live, !videoChat.previewOnly else { return false }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        liveVideoChat.sendText(clean)
        return true
    }

    public func toggleVideoChatMute() { liveVideoChat.toggleMute() }
    public func toggleVideoChatEchoGate() { liveVideoChat.toggleEchoGate() }
    public func stopAiAssistant() { assistant.stop() }
    public func triggerAiWake() {
        guard isConnected else { return }
        guard !aiSettings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendLog(L("唤醒语音助手失败：请先在 Gemini 页配置 Gemini API Key", "Cannot wake AI assistant: configure Gemini API Key first"))
            return
        }
        guard !liveVideoChat.isActive && !isStartingVideoChat && !liveTranslator.isActive && !isStartingTranslate
                && !isBluetoothSnapping && !aiPhotoBusy && !isSyncingMedia && !isCustomStreaming else {
            appendLog(L("当前正在视频对话、推流、同传、媒体同步或蓝牙抓拍，请先结束后再唤醒语音助手", "Stop video chat, streaming, translation, sync, or Bluetooth capture before waking AI assistant"))
            return
        }
        // 手机发起 aivsWake() 时，O95 会直接开始推送麦克风语音流而不会回发 aivsWakeUp 事件，
        // 必须同步启动本地 AiAssistant 进入聆听态并连接 Gemini Live，否则眼镜语音包会被丢弃！
        assistant.onWake(cmd: 5, settings: aiSettings)
        session?.send(GlassesCommands.aivsWake())
    }

    // MARK: - 小米云账号登录与拉取 Key

    public func cloudLogin(password: String) {
        cloudBusy = true
        cloudStatus = L("正在登录小米账号…", "Signing in to Xiaomi Account…")
        cloudNeeds2FA = nil
        cloudCodeSent = false
        let user = cloudAccount
        Task {
            do {
                let res = try await cloud.login(user: user, password: password)
                switch res {
                case .done(let auth):
                    await loadCloudDevices(auth)
                case .needsCode(let email, let sms):
                    cloudNeeds2FA = (email, sms)
                    cloudStatus = L("需要二次验证，请发送验证码", "Two-factor verification required")
                }
            } catch {
                if password.isEmpty {
                    cloudLoggedInUserId = ""
                }
                cloudStatus = L("登录失败：\(error.localizedDescription)", "Sign-in failed: \(error.localizedDescription)")
                appendLog(L("小米云：\(error.localizedDescription)", "Xiaomi Cloud: \(error.localizedDescription)"))
            }
            cloudBusy = false
        }
    }

    public func cloudSendCode(email: Bool) {
        cloudBusy = true
        cloudStatus = L("正在发送验证码…", "Sending verification code…")
        Task {
            do {
                try await cloud.sendCode(email: email)
                cloudCodeSent = true
                cloudStatus = email
                    ? L("验证码已发送到邮箱", "Verification code sent to email")
                    : L("验证码已通过短信发送", "Verification code sent via SMS")
            } catch {
                cloudStatus = L("发送失败：\(error.localizedDescription)", "Failed to send code: \(error.localizedDescription)")
            }
            cloudBusy = false
        }
    }

    public func cloudVerifyCode(email: Bool, code: String) {
        cloudBusy = true
        cloudStatus = L("正在校验验证码…", "Verifying code…")
        Task {
            do {
                let auth = try await cloud.verifyCode(email: email, code: code)
                cloudNeeds2FA = nil
                cloudCodeSent = false
                await loadCloudDevices(auth)
            } catch {
                cloudStatus = L("验证失败：\(error.localizedDescription)", "Verification failed: \(error.localizedDescription)")
            }
            cloudBusy = false
        }
    }

    public func useCloudDevice(_ device: XiaomiCloud.Device) {
        encryptKeyHex = device.encryptKey
        if !device.mac.isEmpty { selectedAddress = device.mac.uppercased() }
        appendLog(L(
            "已选择云端设备：\(device.name.isEmpty ? device.model : device.name) (\(device.mac))",
            "Selected cloud device: \(device.name.isEmpty ? device.model : device.name) (\(device.mac))"
        ))
    }

    public func cloudLogout() {
        cloud.logout()
        cloudLoggedInUserId = ""
        cloudDevices = []
        cloudNeeds2FA = nil
        cloudStatus = L("已退出登录", "Signed out")
    }

    public func appendLog(_ line: String) {
        let stamped = "\(timeFormatter.string(from: Date())) \(line)"
        logs.append(LogEntry(text: stamped))
        if logs.count > 400 {
            logs.removeFirst(logs.count - 400)
        }
        onLogAppended?(stamped)
    }

    public func clearLogs() { logs.removeAll() }

    // MARK: - Private

    private func loadCloudDevices(_ auth: XiaomiCloud.Auth) async {
        cloudLoggedInUserId = auth.userId
        cloudStatus = L("登录成功（\(auth.userId)），正在拉取眼镜列表…", "Signed in (\(auth.userId)), fetching glasses…")
        do {
            let list = try await cloud.fetchDevices(auth: auth)
            cloudDevices = list
            if list.isEmpty {
                cloudStatus = L("该账号下暂未查到已绑定眼镜", "No bound glasses found on this account")
            } else {
                cloudStatus = L("已获取 \(list.count) 台设备，点击即可填入密钥", "Fetched \(list.count) device(s). Tap to fill encrypt_key")
                if encryptKeyHex.isEmpty, let first = list.first, !first.encryptKey.isEmpty {
                    useCloudDevice(first)
                }
            }
        } catch {
            cloudStatus = L("拉取设备失败：\(error.localizedDescription)", "Failed to fetch devices: \(error.localizedDescription)")
        }
    }

    private func handlePacket(_ packet: Data) {
        if let envelope = try? Proto.decode(packet), let pktType = Proto.scalar(envelope, 1) {
            if pktType == 2 {
                sawSystemReplyThisSession = true
            } else if pktType == 14 || pktType == 18 || pktType == 23 {
                isAr1ChannelResponsive = true
                if isAr1ChannelSuspectedOccupied {
                    isAr1ChannelSuspectedOccupied = false
                }
                ar1ProbeTask?.cancel()
                ar1ProbeTask = nil
            }
        }
        if let s = GlassesSettings.parse(packet) {
            settingsData = s
        }
        if let bat = GlassesCommands.batteryCapacity(from: packet) {
            batteryPercent = bat
        }
        lastPacketDump = GlassesCommands.carriesWifiCredentials(packet)
            ? L("（报文含 Wi-Fi 密码，已隐藏）", "(Packet contains Wi-Fi credentials, hidden)")
            : GlassesCommands.dump(packet)
        guard let event = GlassesEvents.parse(packet) else { return }
        appendLog(L("事件：\(event.summary)", "Event: \(event.summary)"))

        switch event {
        case .mediaReport(let files):
            let valid = files.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !valid.isEmpty else { break }
            var merged = glassesMedia
            for f in valid where !merged.contains(where: { $0.id == f.id }) {
                merged.insert(f, at: 0)
            }
            if merged.count > 200 { merged = Array(merged.prefix(200)) }
            glassesMedia = merged
            downloadThumbnails(ids: valid.map(\.id))
        case .recordStatus(let status, let file, _, _):
            isAudioRecording = (status == 0)
            if let file,
               !file.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !glassesMedia.contains(where: { $0.id == file.id }) {
                glassesMedia.insert(file, at: 0)
            }
        case .recordResponse(let code, _, _):
            liveTranslator.onRecordResponse(code: code)
        case .wifiApResult(let code, let hotspot):
            if hotspotContinuation != nil {
                finishHotspotWait(.result(code: code, hotspot: hotspot))
            } else if code == 0, let hotspot, activeHotspot == nil {
                // 同步已取消或超时后才迟到的应答：没人会用这个热点，立即关掉以免白耗电
                session?.send(GlassesCommands.disableWifiAp(hotspot))
            }
        case .alertStatus(let bat, let cam, let rec, _, _, _):
            if let bat { batteryPercent = bat }
            if let cam {
                cameraStatusCode = cam
                isRecordingVideo = (cam == 5)
            }
            if let rec {
                isAudioRecording = (rec == 1)
            }
        case .wifiResult(let ssid, let code, let ip):
            let status = GlassesEvents.wifiCodes[code] ?? "code=\(code)"
            wifiStatus = "\(ssid)：\(status)\(ip.isEmpty ? "" : " (\(ip))")"
            // 眼镜连上热点或局域网后立即刷新本机 IP 列表（例如 bridge100）
            if code == 0 {
                refreshLocalIps()
            }
        case .liveStatus(let code, _):
            if code == 2 { isCustomStreaming = false }
            liveVideoChat.onLiveStatus(code: code, summary: event.summary)
        case .aivsWakeUp(let cmd, _, _, _):
            if liveVideoChat.isActive || isStartingVideoChat || liveTranslator.isActive || isStartingTranslate
                || isBluetoothSnapping || aiPhotoBusy || isSyncingMedia || isCustomStreaming {
                session?.send(GlassesCommands.aivsStopCapture())
            } else {
                assistant.onWake(cmd: cmd, settings: aiSettings)
            }
        case .aivsInstructions(let types):
            if types.contains(3) { assistant.onStopCapture() }
        case .misProperties(let did, let props):
            if let did, !did.isEmpty, did != GlassesCommands.misDid {
                GlassesCommands.misDid = did
                defaults.set(did, forKey: "mis_did")
            }
            if let batProp = props.last(where: { $0.miid == 1 && $0.siid == 3 && $0.piid == 2 }),
               let bat = Int(batProp.value), (0...100).contains(bat) {
                batteryPercent = bat
            }
        case .misActionResponse(let did, _, _, _):
            if let did, !did.isEmpty, did != GlassesCommands.misDid {
                GlassesCommands.misDid = did
                defaults.set(did, forKey: "mis_did")
            }
        default:
            break
        }
    }

    private func handleVoice(_ data: Data) {
        if RecordAudio.isRecordAudio(data) {
            liveTranslator.onRecordAudio(data)
            return
        }
        assistant.onVoicePacket(data)
        guard data.count >= 12 else { return }
        let b = [UInt8](data)
        guard b[1] == 2 else { return }
        let type = (Int(b[4]) << 8) | Int(b[5])
        guard type != 1 && type != 2 else { return }

        let maxAiImageBytes = 2 << 20 // 2 MB 上限（实际 576×432 / 960×720 JPEG 通常 30-150 KB）
        let rawTotal = (UInt32(b[6]) << 24) | (UInt32(b[7]) << 16) | (UInt32(b[8]) << 8) | UInt32(b[9])
        let contentLen = (Int(b[10]) << 8) | Int(b[11])
        let payload: Data
        if contentLen > 0 && 12 + contentLen <= data.count {
            payload = Data(b[12..<(12 + contentLen)])
        } else if data.count > 12 {
            payload = Data(b[12...])
        } else {
            payload = Data()
        }

        // O95 实机抓包证实：传图期间会穿插 type=5 (OCR/元数据) 与 type=10 (非 JPEG 摘要)，
        // 必须与预览图 (3/4) 和高清原图 (9/11) 严格隔离，绝不能覆盖正在接收的 JPEG 缓冲区！
        switch type {
        case 3: // 576×432 预览图首片
            guard rawTotal > 0, rawTotal <= UInt32(maxAiImageBytes) else {
                appendLog("Voice image ignored: type=3 invalid total=\(rawTotal)")
                resetPreviewImageBuffer()
                return
            }
            aiPreviewBuffer = Data()
            aiPreviewTotal = Int(rawTotal)
            aiPreviewChunkCount = 1
            aiPreviewBuffer.append(payload)
            appendLog(L("收到蓝牙预览图首片：type=3 total=\(rawTotal) B", "Voice preview start: type=3 total=\(rawTotal) B"))
            checkPreviewImageComplete()

        case 4: // 576×432 预览图后续分片
            guard aiPreviewTotal > 0, aiPreviewTotal <= maxAiImageBytes else { return }
            aiPreviewChunkCount += 1
            aiPreviewBuffer.append(payload)
            checkPreviewImageComplete()

        case 9, 8: // 960×720 高清原图首片（O95 实机为 type=9；兼容 type=8）
            guard rawTotal > 0, rawTotal <= UInt32(maxAiImageBytes) else {
                appendLog("Voice image ignored: type=\(type) invalid total=\(rawTotal)")
                resetHdImageBuffer()
                return
            }
            aiHdBuffer = Data()
            aiHdTotal = Int(rawTotal)
            aiHdChunkCount = 1
            aiHdBuffer.append(payload)
            appendLog(L("收到蓝牙高清图首片：type=\(type) total=\(rawTotal) B", "Voice HD image start: type=\(type) total=\(rawTotal) B"))
            checkHdImageComplete()

        case 11: // 960×720 高清原图后续分片
            guard aiHdTotal > 0, aiHdTotal <= maxAiImageBytes else { return }
            aiHdChunkCount += 1
            aiHdBuffer.append(payload)
            checkHdImageComplete()

        default:
            // type=5 / 10 等辅助元数据帧：直接忽略，不干扰图片重组缓冲
            break
        }
    }

    private func checkPreviewImageComplete() {
        guard aiPreviewTotal > 0, aiPreviewBuffer.count >= aiPreviewTotal else { return }
        let img = aiPreviewBuffer.count == aiPreviewTotal ? aiPreviewBuffer : Data(aiPreviewBuffer.prefix(aiPreviewTotal))
        let chunks = aiPreviewChunkCount
        resetPreviewImageBuffer()
        let isJpeg = img.count >= 2 && img[0] == 0xFF && img[1] == 0xD8
        appendLog(L("蓝牙预览图收齐：\(img.count) B (\(chunks) 片, jpeg=\(isJpeg))", "Voice preview complete: \(img.count) B (\(chunks) chunks, jpeg=\(isJpeg))"))
        guard isJpeg else { return }
        onTestAiImageDelivered?(img)
        if pendingPhotoAskContinuation != nil && pendingVoiceImageExpectType3 {
            finishPhotoAskWait(.image(img))
        } else {
            assistant.onAiImage(img)
        }
    }

    private func checkHdImageComplete() {
        guard aiHdTotal > 0, aiHdBuffer.count >= aiHdTotal else { return }
        let img = aiHdBuffer.count == aiHdTotal ? aiHdBuffer : Data(aiHdBuffer.prefix(aiHdTotal))
        let chunks = aiHdChunkCount
        resetHdImageBuffer()
        let isJpeg = img.count >= 2 && img[0] == 0xFF && img[1] == 0xD8
        appendLog(L("蓝牙高清图收齐：\(img.count) B (\(chunks) 片, jpeg=\(isJpeg))", "Voice HD image complete: \(img.count) B (\(chunks) chunks, jpeg=\(isJpeg))"))
        guard isJpeg else { return }
        if pendingPhotoAskContinuation != nil && !pendingVoiceImageExpectType3 {
            finishPhotoAskWait(.image(img))
        }
    }

    /// 供单元测试验证语音通道 AI 抓拍图重组逻辑
    internal func ingestVoiceForTesting(_ data: Data) {
        handleVoice(data)
    }

    private func resetPreviewImageBuffer() {
        aiPreviewBuffer.removeAll(keepingCapacity: false)
        aiPreviewTotal = 0
        aiPreviewChunkCount = 0
    }

    private func resetHdImageBuffer() {
        aiHdBuffer.removeAll(keepingCapacity: false)
        aiHdTotal = 0
        aiHdChunkCount = 0
    }

    private func resetAiImageBuffer() {
        resetPreviewImageBuffer()
        resetHdImageBuffer()
    }

    private func saveAiSettings() {
        // 非敏感项存 UserDefaults（清空 apiKey 字段）
        var nonSecret = aiSettings
        nonSecret.apiKey = ""
        if let data = try? JSONEncoder().encode(nonSecret) {
            defaults.set(data, forKey: "ai_settings_json")
        }
        // 仅当用户手动输入了非环境变量的 API Key 时才写入 Keychain；启动环境变量注入的 Key 绝不落盘
        if !aiSettings.apiKey.isEmpty && aiSettings.apiKey != envApiKey {
            secretStore.save(aiSettings.apiKey, account: "gemini_api_key")
        } else if aiSettings.apiKey.isEmpty {
            secretStore.delete(account: "gemini_api_key")
        }
        assistant?.resetSession()
    }
}

import CoreGraphics
import Foundation
import Security

public struct VideoChatTranscriptLine: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var heard: String
    public var answer: String
    public var typed: Bool

    public init(id: UUID = UUID(), heard: String, answer: String, typed: Bool) {
        self.id = id
        self.heard = heard
        self.answer = answer
        self.typed = typed
    }
}

public struct VideoChatSnapshot: Sendable {
    public enum Phase: String, Sendable {
        case idle
        case starting
        case waitingVideo
        case live
        case reconnecting

        public var localizedTitle: String {
            switch self {
            case .idle: return L("未开始", "Idle")
            case .starting: return L("启动中", "Starting")
            case .waitingVideo: return L("等待画面", "Waiting for Video")
            case .live: return L("对话中", "Live")
            case .reconnecting: return L("重连中", "Reconnecting")
            }
        }
    }

    public var phase: Phase = .idle
    public var previewOnly: Bool = false
    public var speaking: Bool = false
    public var muted: Bool = false
    public var echoGate: Bool = true
    public var framesSent: Int = 0
    public var audioPackets: Int = 0
    public var streamResolution: String = ""
    public var rtmpClient: String? = nil
    public var lines: [VideoChatTranscriptLine] = []
    public var current: VideoChatTranscriptLine? = nil
    public var error: String? = nil

    public var isActive: Bool { phase != .idle }
}

/// 实时多模态视频对话引擎：眼镜 RTMP 480p15 → NWListener → VideoToolbox(1 FPS JPEG) + AudioToolbox(16kHz PCM) → Gemini Live → AVAudioEngine 播放
public final class LiveVideoChat: @unchecked Sendable {
    public static let systemPrompt = "You are a helpful voice assistant running on smart glasses with a live first-person camera feed (about one frame per second). Answer briefly, naturally, and conversationally in the language the user speaks. Never use markdown, bullet points, or numbered lists. Describe what is currently visible directly. When a question requires up-to-date or real-time information (news, stock prices, weather, recent events), use Google Search."

    private let queue = DispatchQueue(label: "com.miglassmod.video-chat")
    private let stateLock = NSLock()
    private var _isActive = false

    private let sendToGlasses: (Data) -> Bool
    private let log: (String) -> Void
    private let onSnapshot: (VideoChatSnapshot) -> Void
    private let onPreviewFrame: (CGImage, Int) -> Void

    private var rtmpServer: RtmpServer?
    private var videoSampler: VideoFrameSampler?
    private var aacDecoder: AacAudioDecoder?
    private var gemini: GeminiLiveClient?
    private let player: PcmAudioPlayer

    private var snapshot = VideoChatSnapshot()
    private var activeSettings = AiSettingsConfig()
    private var sessionGeneration = 0
    private var listenerGeneration: UInt64 = 0
    private var listenerEverReady = false
    private var listenerRebuildCount = 0
    private var isInBackground = false
    private var isRebuildingListener = false
    private var rebuildGraceUntil: Date = .distantPast
    private var needsListenerRebuildOnForeground = false
    private var geminiGeneration = 0
    private var speakingTurn = 0
    private var speakingGateUntil: Date = .distantPast
    private var resumeHandle: String?
    private var reconnects = 0
    private var currentLineId = UUID()
    private var heard = ""
    private var said = ""
    private var currentTyped = false
    private var previewOnlyMode = false
    private var activeLocalIp = ""
    private var activeStreamToken = ""
    private var activeResolution = 1
    private var activeFps = 15

    // 看门狗定时器（无画面 25s / 画面卡顿 10s / Gemini setup 15s / 稳定连接 30s 清零重连计数）
    private var noVideoWork: DispatchWorkItem?
    private var videoStallWork: DispatchWorkItem?
    private var setupTimeoutWork: DispatchWorkItem?
    private var stableResetWork: DispatchWorkItem?

    public var isActive: Bool { stateLock.withLock { _isActive } }

    public init(
        sendToGlasses: @escaping (Data) -> Bool,
        log: @escaping (String) -> Void,
        onSnapshot: @escaping (VideoChatSnapshot) -> Void,
        onPreviewFrame: @escaping (CGImage, Int) -> Void
    ) {
        self.sendToGlasses = sendToGlasses
        self.log = log
        self.onSnapshot = onSnapshot
        self.onPreviewFrame = onPreviewFrame
        self.player = PcmAudioPlayer(onLog: log)
    }

    /// 启动实时视频对话（或纯 RTMP 画面预览模式，用于配合官方 Gemini App 屏幕共享）
    public func start(localIp: String, settings: AiSettingsConfig, previewOnly: Bool = false, resolution: Int = 1, fps: Int = 15) {
        queue.async { [weak self] in
            guard let self, !self.isActive else { return }
            let ip = localIp.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ip.isEmpty else {
                self.update { $0.error = L("未检测到本机局域网 / 热点 IP", "No local Wi-Fi / Hotspot IP detected") }
                return
            }
            if !previewOnly && settings.apiKey.isEmpty {
                self.update { $0.error = L("请先配置 Gemini API Key", "Please configure your Gemini API Key first") }
                return
            }

            self.activeSettings = settings
            self.activeLocalIp = ip
            self.activeResolution = resolution
            self.activeFps = fps
            self.activeStreamToken = Self.randomStreamToken()
            self.previewOnlyMode = previewOnly
            self.resumeHandle = nil
            self.reconnects = 0
            self.currentLineId = UUID()
            self.heard = ""
            self.said = ""
            self.currentTyped = false
            self.speakingGateUntil = .distantPast
            self.listenerEverReady = false
            self.listenerRebuildCount = 0
            self.isInBackground = false
            self.isRebuildingListener = false
            self.rebuildGraceUntil = .distantPast
            self.needsListenerRebuildOnForeground = false
            self.sessionGeneration += 1
            let frameGen = self.sessionGeneration

            let sampler = VideoFrameSampler(
                sampleIntervalSeconds: 1.0,
                onLog: self.log,
                onPreviewFrame: { [weak self] cg, w, h in
                    self?.onPreviewFrame(cg, frameGen)
                    self?.queue.async {
                        guard let self, self.isActive, self.sessionGeneration == frameGen else { return }
                        self.onVideoActivity(sessionGen: frameGen)
                        if self.snapshot.streamResolution != "\(w)×\(h)" {
                            self.update { $0.streamResolution = "\(w)×\(h)" }
                        }
                    }
                },
                onSampledJpeg: { [weak self] jpeg in
                    self?.handleSampledJpeg(jpeg, sessionGen: frameGen)
                }
            )
            let aac = AacAudioDecoder(onLog: self.log) { [weak self] pcm16k in
                self?.handleDecodedPcm(pcm16k, sessionGen: frameGen)
            }

            self.videoSampler = sampler
            self.aacDecoder = aac
            self.setActive(true)
            self.update {
                $0.phase = .starting
                $0.previewOnly = previewOnly
                $0.speaking = false
                $0.framesSent = 0
                $0.audioPackets = 0
                $0.streamResolution = ""
                $0.rtmpClient = nil
                $0.error = nil
                $0.current = nil
            }

            self.startRtmpListener(ip: ip, streamToken: self.activeStreamToken, sessionGen: frameGen)
            if !previewOnly {
                self.connectGemini()
            } else {
                self.update { $0.phase = .waitingVideo }
            }
            self.armNoVideoWatchdog(sessionGen: frameGen)
        }
    }

    /// 通知引擎 App 进入后台（暂停后台无画面/卡顿看门狗，且后台期间若监听被回收只标记待恢复）
    public func enterBackground() {
        queue.async { [weak self] in
            guard let self, self.isActive else { return }
            self.isInBackground = true
            self.cancelVideoWatchdogs()
        }
    }

    /// iOS 真正经历后台后回到前台时统一执行重建（避免旧 socket 静默失效或迟到的断连/状态码 5 误杀会话）
    public func resumeStreamAfterForeground(localIp: String) {
        queue.async { [weak self] in
            guard let self, self.isActive else { return }
            self.isInBackground = false
            let ip = localIp.trimmingCharacters(in: .whitespacesAndNewlines)
            let useIp = ip.isEmpty ? self.activeLocalIp : ip
            guard !useIp.isEmpty else { return }
            self.activeLocalIp = useIp
            self.needsListenerRebuildOnForeground = false
            self.listenerRebuildCount = 0
            self.rebuildRtmpListener(ip: useIp, sessionGen: self.sessionGeneration)
        }
    }

    private func rebuildRtmpListener(ip: String, sessionGen: Int) {
        self.isRebuildingListener = true
        self.rebuildGraceUntil = Date().addingTimeInterval(5.0)
        self.activeStreamToken = Self.randomStreamToken()
        let oldServer = self.rtmpServer
        self.rtmpServer = nil
        self.listenerGeneration &+= 1
        let expectedRebuildGen = self.listenerGeneration
        self.videoSampler?.reset()
        self.aacDecoder?.reset()
        self.cancelVideoWatchdogs()

        let restart: () -> Void = { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.isActive,
                      self.sessionGeneration == sessionGen,
                      self.listenerGeneration == expectedRebuildGen else { return }
                // 若重建途中 App 再次切入后台，只标记待恢复而不启动监听与 25s 看门狗
                if self.isInBackground {
                    self.isRebuildingListener = false
                    self.needsListenerRebuildOnForeground = true
                    return
                }
                self.startRtmpListener(ip: ip, streamToken: self.activeStreamToken, sessionGen: sessionGen)
                self.armNoVideoWatchdog(sessionGen: sessionGen)
                self.log(L("VideoChat: 已重建 RTMP 监听并重新通知眼镜推流", "VideoChat: Rebuilt RTMP listener and signaled glasses"))
            }
        }
        if let oldServer {
            oldServer.stop(completion: restart)
        } else {
            restart()
        }
    }

    /// 供回归测试模拟运行中的 RTMP 监听被系统回收触发 .failed
    internal func simulateRtmpListenerFailureForTesting(_ reason: String) {
        queue.async { [weak self] in
            self?.rtmpServer?.simulateListenerFailureForTesting(reason)
        }
    }

    public func stop(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            defer { completion?() }
            self?.stopNow(error: nil, sendStop: true)
        }
    }

    public func sendText(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, self.isActive, let g = self.gemini, g.isReady else { return }
            if !self.said.isEmpty { self.commitLine() }
            self.heard = self.heard.isEmpty ? clean : "\(self.heard) \(clean)"
            self.currentTyped = true
            self.publishCurrent()
            g.sendText(clean)
        }
    }

    public func toggleMute() {
        queue.async { [weak self] in
            guard let self else { return }
            self.update { $0.muted.toggle() }
        }
    }

    public func toggleEchoGate() {
        queue.async { [weak self] in
            guard let self else { return }
            self.update { $0.echoGate.toggle() }
            // 统一重置回声门、播放器和 speaking 状态，彻底防止切开关时卡死麦克风
            self.resetSpeakingState()
            if self.isActive && !self.previewOnlyMode && self.gemini != nil {
                self.geminiGeneration += 1
                self.setupTimeoutWork?.cancel()
                self.stableResetWork?.cancel()
                self.gemini?.close()
                self.gemini = nil
                self.update { $0.phase = .reconnecting }
                self.connectGemini()
            }
        }
    }

    public func onLiveStatus(code: Int64, summary: String) {
        queue.async { [weak self] in
            guard let self, self.isActive else { return }
            switch code {
            case 1:
                self.log(L("VideoChat: 眼镜确认开始推流", "VideoChat: Glasses confirmed RTMP stream start"))
            case 15:
                self.log(L("VideoChat: 眼镜 RTMP 正在重连", "VideoChat: Glasses RTMP reconnecting"))
            case 2, 5:
                // 后台挂起或正在重建监听/宽限期内，旧推流断开触发的 2(已停止) / 5(RTMP 失败) 不应杀掉整个会话
                if self.isInBackground || self.isRebuildingListener || Date() < self.rebuildGraceUntil {
                    self.needsListenerRebuildOnForeground = true
                    self.log("VideoChat: ignored transient liveStatus(\(code)) during background/rebuild")
                    return
                }
                if code == 2 {
                    self.stopNow(error: L("眼镜停止了推流", "Glasses stopped streaming"), sendStop: false)
                } else {
                    self.stopNow(error: L("眼镜推流异常：\(summary)", "Glasses stream error: \(summary)"), sendStop: false)
                }
            default:
                self.stopNow(error: L("眼镜推流异常：\(summary)", "Glasses stream error: \(summary)"), sendStop: false)
            }
        }
    }

    public func onDisconnected() {
        queue.async { [weak self] in
            if self?.isActive == true {
                self?.stopNow(error: L("眼镜已断开连接", "Glasses disconnected"), sendStop: false)
            }
        }
    }

    // MARK: - Private RTMP & Watchdogs

    private func startRtmpListener(ip: String, streamToken: String, sessionGen: Int) {
        listenerGeneration &+= 1
        let lGen = listenerGeneration
        let previewOnly = self.previewOnlyMode
        let sampler = self.videoSampler
        let aac = self.aacDecoder

        let server = RtmpServer(
            port: RtmpServer.defaultPort,
            expectedStream: streamToken,
            callbacks: RtmpServer.Callbacks(
                onLog: self.log,
                onReady: { [weak self] boundPort in
                    self?.queue.async {
                        guard let self, self.isActive, self.sessionGeneration == sessionGen, self.listenerGeneration == lGen else { return }
                        let wasRebuilding = self.isRebuildingListener
                        self.listenerEverReady = true
                        self.listenerRebuildCount = 0
                        self.isRebuildingListener = false
                        if wasRebuilding {
                            self.rebuildGraceUntil = Date().addingTimeInterval(4.0)
                        }
                        let url = "rtmp://\(ip):\(boundPort)/live/\(streamToken)"
                        if !self.sendToGlasses(GlassesCommands.liveStart(url: url, resolution: self.activeResolution, fps: self.activeFps, streamMode: 1)) {
                            self.stopNow(error: L("眼镜未连接，请先连接眼镜", "Glasses not connected"), sendStop: false)
                            return
                        }
                        self.log("VideoChat: RTMP ready -> signaled glasses (\(url))")
                    }
                },
                onFailed: { [weak self] err in
                    self?.queue.async {
                        guard let self, self.isActive, self.sessionGeneration == sessionGen, self.listenerGeneration == lGen else { return }
                        // 若监听曾经成功就绪（例如 iOS 后台挂起导致系统回收监听套接字），不要立刻结束整个视频会话
                        if self.listenerEverReady {
                            self.rtmpServer = nil
                            self.update { $0.rtmpClient = nil }
                            if self.isInBackground {
                                self.needsListenerRebuildOnForeground = true
                                self.log("VideoChat: RTMP listener failed in background (\(err)); will rebuild on foreground")
                                return
                            }
                            self.listenerRebuildCount += 1
                            if self.listenerRebuildCount <= 3 {
                                // 决定重试的瞬间立即开启重建保护与宽限期，覆盖 0.25s 延迟窗口内到达的状态码 2/5
                                self.isRebuildingListener = true
                                self.rebuildGraceUntil = Date().addingTimeInterval(5.0)
                                self.log("VideoChat: RTMP listener failed (\(err)); rebuilding (\(self.listenerRebuildCount)/3)")
                                let retryGen = self.listenerGeneration
                                self.queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                                    guard let self, self.isActive, self.sessionGeneration == sessionGen, self.listenerGeneration == retryGen else { return }
                                    if self.isInBackground {
                                        self.isRebuildingListener = false
                                        self.needsListenerRebuildOnForeground = true
                                        return
                                    }
                                    self.rebuildRtmpListener(ip: self.activeLocalIp, sessionGen: sessionGen)
                                }
                                return
                            }
                        }
                        self.stopNow(
                            error: L("无法启动本地 RTMP 端口 :1935：\(err)", "Cannot listen on RTMP :1935: \(err)"),
                            sendStop: false
                        )
                    }
                },
                onPublish: { [weak self] client, _, _ in
                    self?.queue.async {
                        guard let self, self.isActive, self.sessionGeneration == sessionGen, self.listenerGeneration == lGen else { return }
                        self.update {
                            $0.rtmpClient = client
                            if self.previewOnlyMode { $0.phase = .live }
                        }
                    }
                },
                onVideo: { ts, data in
                    switch Flv.parseVideo(data) {
                    case .config(let cfg): sampler?.onConfig(cfg)
                    case .frame(let frame): sampler?.onFrame(frame, timestampMs: ts)
                    default: break
                    }
                },
                onAudio: { _, data in
                    if !previewOnly { aac?.feed(tag: data) }
                },
                onDisconnect: { [weak self] in
                    self?.queue.async {
                        sampler?.reset()
                        aac?.reset()
                        guard let self, self.isActive, self.sessionGeneration == sessionGen, self.listenerGeneration == lGen else { return }
                        self.update { $0.rtmpClient = nil }
                    }
                }
            )
        )

        do {
            try server.start()
            self.rtmpServer = server
        } catch {
            self.stopNow(
                error: L("无法启动本地 RTMP 端口 :1935：\(error.localizedDescription)", "Cannot start local RTMP server on :1935: \(error.localizedDescription)"),
                sendStop: false
            )
        }
    }

    private func armNoVideoWatchdog(sessionGen: Int) {
        noVideoWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, self.sessionGeneration == sessionGen else { return }
            self.stopNow(
                error: L("25 秒未收到眼镜视频流，请检查眼镜 Wi-Fi / 个人热点是否与本机互通", "No video received from glasses within 25s. Check Wi-Fi / Hotspot connectivity"),
                sendStop: true
            )
        }
        noVideoWork = work
        queue.asyncAfter(deadline: .now() + 25, execute: work)
    }

    private func onVideoActivity(sessionGen: Int) {
        noVideoWork?.cancel()
        noVideoWork = nil
        if snapshot.error != nil {
            update { $0.error = nil }
        }
        videoStallWork?.cancel()
        let stall = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, self.sessionGeneration == sessionGen else { return }
            self.log(L("VideoChat: 超过 10 秒未收到新视频帧，流可能已卡顿", "VideoChat: Video stream stalled for >10s"))
            self.update { $0.error = L("眼镜视频流已超过 10 秒无新帧", "No video frames received for over 10s") }
        }
        videoStallWork = stall
        queue.asyncAfter(deadline: .now() + 10, execute: stall)
    }

    private func cancelVideoWatchdogs() {
        noVideoWork?.cancel()
        noVideoWork = nil
        videoStallWork?.cancel()
        videoStallWork = nil
    }

    private func handleSampledJpeg(_ jpeg: Data, sessionGen: Int) {
        queue.async { [weak self] in
            guard let self, self.isActive, self.sessionGeneration == sessionGen else { return }
            if self.previewOnlyMode {
                self.update { $0.phase = .live }
                return
            }
            if let g = self.gemini, g.isReady, g.sendVideo(jpeg) {
                self.update {
                    $0.framesSent += 1
                    if $0.phase == .starting || $0.phase == .waitingVideo {
                        $0.phase = .live
                    }
                }
            }
        }
    }

    private func handleDecodedPcm(_ pcm: Data, sessionGen: Int) {
        queue.async { [weak self] in
            guard let self, self.isActive, self.sessionGeneration == sessionGen, !self.previewOnlyMode else { return }
            let nextCount = self.snapshot.audioPackets + 1
            if nextCount == 1 || nextCount % 25 == 0 {
                self.update { $0.audioPackets = nextCount }
            } else {
                self.snapshot.audioPackets = nextCount
            }
            guard !self.snapshot.muted else { return }
            if self.snapshot.echoGate && Date() < self.speakingGateUntil { return }
            if let g = self.gemini, g.isReady {
                g.sendAudio(pcm)
            }
        }
    }

    // MARK: - Private Gemini Lifecycle

    private func connectGemini() {
        let s = activeSettings
        geminiGeneration += 1
        let gen = geminiGeneration

        setupTimeoutWork?.cancel()
        let setupTimeout = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, self.geminiGeneration == gen else { return }
            self.reconnect(reason: L("Gemini 握手超时（15s）", "Gemini setup timed out (15s)"), countFailure: true)
        }
        setupTimeoutWork = setupTimeout
        queue.asyncAfter(deadline: .now() + 15, execute: setupTimeout)

        let cfg = GeminiLiveClient.Config(
            tools: false,
            googleSearch: s.googleSearch,
            interruptible: !snapshot.echoGate,
            compression: true,
            resumption: true,
            resumeHandle: resumeHandle
        )
        let client = GeminiLiveClient(
            apiKey: s.apiKey,
            model: s.resolvedLiveModel,
            voice: s.voice,
            systemPrompt: s.systemPrompt(base: Self.systemPrompt),
            config: cfg,
            callbacks: GeminiLiveClient.Callbacks(
                onReady: { [weak self] in
                    self?.guarded(gen) {
                        guard let self else { return }
                        self.setupTimeoutWork?.cancel()
                        self.setupTimeoutWork = nil
                        self.log("VideoChat: Gemini ready")
                        self.update {
                            $0.phase = ($0.framesSent > 0 || $0.rtmpClient != nil) ? .live : .waitingVideo
                            $0.error = nil
                        }
                        // 连接稳定满 30 秒后清零失败计数
                        self.stableResetWork?.cancel()
                        let stableWork = DispatchWorkItem { [weak self] in
                            guard let self, self.isActive, self.geminiGeneration == gen else { return }
                            self.reconnects = 0
                        }
                        self.stableResetWork = stableWork
                        self.queue.asyncAfter(deadline: .now() + 30, execute: stableWork)
                    }
                },
                onAudio: { [weak self] pcm, rate in
                    self?.guarded(gen) {
                        guard let self else { return }
                        self.speakingTurn += 1
                        self.player.write(pcm: pcm, sampleRate: rate)
                        // 根据剩余未播时长动态调整有限回声门上限（至少 30s，最高 120s），避免长回复提前开闸
                        let gateWindow = max(30.0, min(120.0, self.player.remainingPlaybackSeconds + 5.0))
                        self.speakingGateUntil = Date().addingTimeInterval(gateWindow)
                        if !self.snapshot.speaking { self.update { $0.speaking = true } }
                    }
                },
                onInputText: { [weak self] text in
                    self?.guarded(gen) {
                        self?.heard += text
                        self?.publishCurrent()
                    }
                },
                onOutputText: { [weak self] text in
                    self?.guarded(gen) {
                        self?.said += text
                        self?.publishCurrent()
                    }
                },
                onInterrupted: { [weak self] in
                    self?.guarded(gen) {
                        guard let self else { return }
                        self.resetSpeakingState()
                        self.commitLine()
                    }
                },
                onTurnComplete: { [weak self] in
                    self?.guarded(gen) {
                        guard let self else { return }
                        self.reconnects = 0
                        self.commitLine()
                        let turn = self.speakingTurn
                        self.player.drain {
                            self.guarded(gen) {
                                if turn == self.speakingTurn {
                                    self.speakingGateUntil = Date().addingTimeInterval(0.35)
                                    self.update { $0.speaking = false }
                                }
                            }
                        }
                    }
                },
                onResumption: { [weak self] handle in
                    self?.guarded(gen) { self?.resumeHandle = handle }
                },
                onGoAway: { [weak self] info in
                    // 服务端正常轮换不计入失败重连次数
                    self?.guarded(gen) { self?.reconnect(reason: "server goAway \(info)", countFailure: false) }
                },
                onClosed: { [weak self] reason in
                    self?.guarded(gen) { self?.reconnect(reason: reason, countFailure: true) }
                },
                onLog: { [weak self] line in
                    self?.log(line)
                }
            )
        )
        gemini = client
        client.connect()
    }

    private func reconnect(reason: String, countFailure: Bool) {
        geminiGeneration += 1
        setupTimeoutWork?.cancel()
        setupTimeoutWork = nil
        stableResetWork?.cancel()
        stableResetWork = nil
        gemini?.close()
        gemini = nil
        resetSpeakingState()

        if countFailure {
            reconnects += 1
            if reconnects > 4 {
                stopNow(error: L("Gemini 连接中断：\(reason)", "Gemini connection lost: \(reason)"), sendStop: true)
                return
            }
        }
        log(L("VideoChat: 正在重连 Gemini（原因：\(reason)）", "VideoChat: Reconnecting Gemini (\(reason))"))
        update { $0.phase = .reconnecting }
        let delay = countFailure ? TimeInterval(max(0, reconnects - 1)) : 0.3
        let targetGen = geminiGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isActive, self.geminiGeneration == targetGen, self.gemini == nil else { return }
            self.connectGemini()
        }
    }

    private func resetSpeakingState() {
        speakingTurn += 1
        speakingGateUntil = .distantPast
        player.stop()
        if snapshot.speaking {
            update { $0.speaking = false }
        }
    }

    private func stopNow(error: String?, sendStop: Bool) {
        guard isActive else { return }
        setActive(false)
        sessionGeneration += 1
        listenerGeneration &+= 1
        geminiGeneration += 1
        isRebuildingListener = false
        isInBackground = false
        needsListenerRebuildOnForeground = false
        cancelVideoWatchdogs()
        setupTimeoutWork?.cancel()
        setupTimeoutWork = nil
        stableResetWork?.cancel()
        stableResetWork = nil

        if sendStop { _ = sendToGlasses(GlassesCommands.liveStop()) }
        rtmpServer?.stop()
        rtmpServer = nil
        videoSampler?.reset()
        videoSampler = nil
        aacDecoder?.reset()
        aacDecoder = nil
        speakingTurn += 1
        speakingGateUntil = .distantPast
        gemini?.close()
        gemini = nil
        player.shutdown()
        commitLine()
        update {
            $0.phase = .idle
            $0.speaking = false
            $0.rtmpClient = nil
            $0.streamResolution = ""
            $0.current = nil
            $0.error = error
        }
    }

    private func setActive(_ active: Bool) {
        stateLock.withLock { _isActive = active }
    }

    private func guarded(_ gen: Int, _ block: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self, self.isActive, self.geminiGeneration == gen else { return }
            block()
        }
    }

    private func commitLine() {
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = said.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = currentTyped
        let lineId = currentLineId
        currentLineId = UUID()
        heard = ""
        said = ""
        currentTyped = false
        guard !h.isEmpty || !a.isEmpty else { return }
        update {
            $0.lines.append(VideoChatTranscriptLine(id: lineId, heard: h, answer: a, typed: typed))
            if $0.lines.count > 50 { $0.lines.removeFirst($0.lines.count - 50) }
            $0.current = nil
        }
    }

    private func publishCurrent() {
        update {
            $0.current = VideoChatTranscriptLine(
                id: currentLineId,
                heard: heard.trimmingCharacters(in: .whitespacesAndNewlines),
                answer: said.trimmingCharacters(in: .whitespacesAndNewlines),
                typed: currentTyped
            )
        }
    }

    private func update(_ mutate: (inout VideoChatSnapshot) -> Void) {
        mutate(&snapshot)
        onSnapshot(snapshot)
    }

    private static func randomStreamToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return "xl_" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}

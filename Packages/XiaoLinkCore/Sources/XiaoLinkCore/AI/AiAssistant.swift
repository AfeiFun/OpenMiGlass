import Foundation

public struct AiSettingsConfig: Codable, Equatable, Sendable {
    public var apiKey: String
    public var liveModel: String
    public var visionModel: String
    public var voice: String
    public var language: String
    public var customInstructions: String
    public var googleSearch: Bool

    public static let defaultLiveModel = "gemini-4-live"
    public static let defaultVisionModel = "gemini-flash-latest"

    public static let voices: [String] = [
        "Zephyr", "Puck", "Charon", "Kore", "Fenrir", "Leda", "Orus", "Aoede",
        "Callirrhoe", "Autonoe", "Enceladus", "Iapetus", "Umbriel", "Algieba",
    ]

    public init(
        apiKey: String = "",
        liveModel: String = "",
        visionModel: String = "",
        voice: String = "",
        language: String = "",
        customInstructions: String = "",
        googleSearch: Bool = false
    ) {
        self.apiKey = apiKey
        self.liveModel = liveModel
        self.visionModel = visionModel
        self.voice = voice
        self.language = language
        self.customInstructions = customInstructions
        self.googleSearch = googleSearch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        self.liveModel = try c.decodeIfPresent(String.self, forKey: .liveModel) ?? ""
        self.visionModel = try c.decodeIfPresent(String.self, forKey: .visionModel) ?? ""
        self.voice = try c.decodeIfPresent(String.self, forKey: .voice) ?? ""
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        self.customInstructions = try c.decodeIfPresent(String.self, forKey: .customInstructions) ?? ""
        self.googleSearch = try c.decodeIfPresent(Bool.self, forKey: .googleSearch) ?? false
    }

    public var resolvedLiveModel: String { liveModel.isEmpty ? Self.defaultLiveModel : liveModel }
    public var resolvedVisionModel: String { visionModel.isEmpty ? Self.defaultVisionModel : visionModel }

    public func systemPrompt(base: String) -> String {
        var out = base
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let custom = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lang.isEmpty || !custom.isEmpty {
            out += "\n\nUser preferences:"
        }
        if !lang.isEmpty { out += "\n- Always answer in \(lang)." }
        if !custom.isEmpty { out += "\n\(custom)" }
        return out
    }
}

public struct AiTurnRecord: Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let question: String
    public let answer: String
    public let photoData: Data?
    public let captured: Bool
    public let error: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date,
        question: String,
        answer: String,
        photoData: Data?,
        captured: Bool,
        error: String?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.question = question
        self.answer = answer
        self.photoData = photoData
        self.captured = captured
        self.error = error
    }
}

/// 蓝牙语音助手（镜腿唤醒 → L2 ch3 mSBC → Gemini Live → 语音播报 + take_photo 拍照识图，含会话/轮次代次隔离与超时看门狗）
public final class AiAssistant: @unchecked Sendable {
    public enum Phase: String, Sendable {
        case idle
        case listening
        case thinking
        case speaking

        public var localizedTitle: String {
            switch self {
            case .idle: return L("待机", "Ready")
            case .listening: return L("聆听中", "Listening")
            case .thinking: return L("思考中", "Thinking")
            case .speaking: return L("回复中", "Speaking")
            }
        }
    }

    public static let systemPrompt = "You are a voice assistant running on smart glasses. Answer briefly and conversationally in the language the user speaks. No markdown or bullet lists. When a question requires up-to-date or real-time information (news, stock prices, weather, sports, recent events), use Google Search. When a question is about what the user sees, call take_photo with the question and answer from its result. When the user asks to take or save a picture, call capture_photo."

    private let queue = DispatchQueue(label: "com.miglassmod.ai-assistant")
    private let sendToGlasses: (Data) -> Void
    private let log: (String) -> Void
    private let onPhase: (Phase) -> Void
    private let onTurn: (AiTurnRecord) -> Void

    private let player: PcmAudioPlayer
    private let decoder = MsbcDecoder()
    private var gemini: GeminiLiveClient?
    private var sessionSettings = AiSettingsConfig()
    private var sessionGen: UInt64 = 0
    private var turnGen: UInt64 = 0

    private var phase: Phase = .idle
    private var heard = ""
    private var said = ""
    private var currentPhoto: Data?
    private var currentCaptured = false
    private var currentError: String?
    private var micPackets = 0

    private var pendingPhotoCall: (id: String, name: String, question: String, sessionGen: UInt64, turnGen: UInt64)?
    private var awaitingToolAnswer = false
    private var idleCloseWork: DispatchWorkItem?
    private var photoTimeoutWork: DispatchWorkItem?
    private var listeningTimeoutWork: DispatchWorkItem?
    private var thinkingTimeoutWork: DispatchWorkItem?
    private var responseTimeoutWork: DispatchWorkItem?

    public init(
        sendToGlasses: @escaping (Data) -> Void,
        log: @escaping (String) -> Void,
        onPhase: @escaping (Phase) -> Void,
        onTurn: @escaping (AiTurnRecord) -> Void
    ) {
        self.sendToGlasses = sendToGlasses
        self.log = log
        self.onPhase = onPhase
        self.onTurn = onTurn
        self.player = PcmAudioPlayer(audioSessionPolicy: .playbackMixWithDucking, onLog: log)
    }

    public func onWake(cmd: Int, settings: AiSettingsConfig) {
        queue.async { [weak self] in
            self?.startListening(source: "cmd=\(cmd)", settings: settings)
        }
    }

    public func stop(deactivateAudioSession: Bool = true, completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            if self.phase != .idle {
                self.log("AI: user stopped turn")
                self.sessionGen &+= 1
                self.gemini?.close()
                self.gemini = nil
                self.resetPendingToolState()
                self.finishTurn(deactivateAudioSession: deactivateAudioSession)
            }
            // 即使已在 .idle 也彻底关闭音频引擎并等待其串行队列停稳后再回调，避免切视频对话路由时被旧播放器重设 .playback
            self.player.shutdown(deactivateAudioSession: deactivateAudioSession) {
                completion?()
            }
        }
    }

    public func onDisconnected() {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionGen &+= 1
            self.turnGen &+= 1
            self.resetPendingToolState()
            self.cancelTurnTimeouts()
            self.idleCloseWork?.cancel()
            self.idleCloseWork = nil
            self.gemini?.close()
            self.gemini = nil
            self.player.shutdown()
            if self.phase != .idle {
                self.commitTurn()
                self.phase = .idle
                self.onPhase(.idle)
            }
        }
    }

    public func resetSession() {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionGen &+= 1
            self.turnGen &+= 1
            self.resetPendingToolState()
            self.cancelTurnTimeouts()
            self.gemini?.close()
            self.gemini = nil
            self.player.shutdown()
            if self.phase != .idle {
                self.finishTurn()
            }
        }
    }

    public func onStopCapture() {
        queue.async { [weak self] in
            guard let self, self.phase == .listening else { return }
            if self.micPackets == 0 {
                self.finishTurn()
                return
            }
            self.gemini?.endAudio()
            self.setPhase(.thinking)
            self.armThinkingTimeout(expectedTurn: self.turnGen)
        }
    }

    public func onVoicePacket(_ data: Data) {
        guard data.count > 12 else { return }
        let b = [UInt8](data)
        guard b[1] == 2 else { return }
        let type = (Int(b[4]) << 8) | Int(b[5])
        guard type == 1 || type == 2 else { return }
        let payload = Data(b[12...])
        queue.async { [weak self] in
            guard let self, self.phase == .listening else { return }
            self.micPackets += 1
            if self.micPackets == 1 {
                self.log("AI: 收到眼镜麦克风语音流")
            }
            let pcm = self.decoder.decode(payload)
            if !pcm.isEmpty {
                self.gemini?.sendAudio(pcm)
            }
        }
    }

    public func onAiImage(_ jpeg: Data) {
        queue.async { [weak self] in
            guard let self, let call = self.pendingPhotoCall else { return }
            self.pendingPhotoCall = nil
            self.photoTimeoutWork?.cancel()
            self.photoTimeoutWork = nil
            self.sendToGlasses(GlassesCommands.aivsMultiModal(cmd: 2))
            self.currentPhoto = jpeg
            let s = self.sessionSettings
            self.log("AI: received 576×432 snapshot (\(jpeg.count) B), calling \(s.resolvedVisionModel)")
            Task { [weak self] in
                let response: [String: Any]
                do {
                    let text = try await GeminiVisionClient.ask(
                        apiKey: s.apiKey,
                        model: s.resolvedVisionModel,
                        jpeg: jpeg,
                        question: call.question,
                        googleSearch: s.googleSearch
                    )
                    response = ["result": text]
                } catch {
                    response = ["error": "Vision failed: \(error.localizedDescription)"]
                }
                self?.queue.async {
                    guard let self, self.sessionGen == call.sessionGen, self.turnGen == call.turnGen else { return }
                    self.gemini?.sendToolResponse(id: call.id, name: call.name, response: response)
                    self.awaitingToolAnswer = true
                    self.armThinkingTimeout(expectedTurn: call.turnGen)
                }
            }
        }
    }

    private func startListening(source: String, settings s: AiSettingsConfig) {
        guard !s.apiKey.isEmpty else {
            log(L("AI: 未配置 Gemini API Key", "AI: Gemini API Key not configured"))
            return
        }
        idleCloseWork?.cancel()
        idleCloseWork = nil
        resetPendingToolState()
        cancelTurnTimeouts()

        let interruptedActiveTurn = (phase == .speaking || phase == .thinking)
        if phase != .idle { commitTurn() }
        if phase == .speaking { player.stop() }

        // 若打断了上一轮仍在播报/思考的回复，重建 Gemini 会话以彻底杜绝旧轮次残留音频混入新轮次并误关麦克风
        if interruptedActiveTurn {
            sessionGen &+= 1
            gemini?.close()
            gemini = nil
        }

        turnGen &+= 1
        heard = ""
        said = ""
        currentPhoto = nil
        currentCaptured = false
        currentError = nil
        decoder.reset()
        micPackets = 0

        if gemini?.isOpen != true {
            sessionGen &+= 1
            let sGen = sessionGen
            sessionSettings = s
            let client = GeminiLiveClient(
                apiKey: s.apiKey,
                model: s.resolvedLiveModel,
                voice: s.voice,
                systemPrompt: s.systemPrompt(base: Self.systemPrompt),
                config: GeminiLiveClient.Config(tools: true, googleSearch: s.googleSearch),
                callbacks: makeCallbacks(forSession: sGen)
            )
            gemini = client
            client.connect()
        }
        log("AI: listening (\(source))")
        setPhase(.listening)
        armListeningTimeout(expectedTurn: turnGen)
    }

    private func makeCallbacks(forSession sGen: UInt64) -> GeminiLiveClient.Callbacks {
        GeminiLiveClient.Callbacks(
            onReady: { [weak self] in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen else { return }
                    self.log("AI: Gemini session ready")
                }
            },
            onAudio: { [weak self] pcm, rate in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen else { return }
                    // 仅在活跃轮次且已经开始思考/收听有效输入后接收回复音频，避免上一轮残留音频误关麦克风
                    if self.phase == .idle { return }
                    if self.phase == .listening && self.micPackets == 0 { return }

                    self.listeningTimeoutWork?.cancel()
                    self.listeningTimeoutWork = nil
                    self.thinkingTimeoutWork?.cancel()
                    self.thinkingTimeoutWork = nil
                    if self.awaitingToolAnswer { self.awaitingToolAnswer = false }
                    if self.phase == .listening || self.phase == .thinking {
                        if self.phase == .listening { self.sendToGlasses(GlassesCommands.aivsStopCapture()) }
                        self.setPhase(.speaking)
                    }
                    if self.phase == .speaking {
                        // 每收到音频块就刷新响应看门狗，避免正常长回复超过 45s 被硬截断
                        self.armResponseTimeout(expectedTurn: self.turnGen)
                        self.player.write(pcm: pcm, sampleRate: rate)
                    }
                }
            },
            onInputText: { [weak self] text in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen, self.phase != .idle else { return }
                    self.heard += text
                }
            },
            onOutputText: { [weak self] text in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen, self.phase != .idle else { return }
                    self.said += text
                }
            },
            onInterrupted: { [weak self] in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen else { return }
                    self.player.stop()
                }
            },
            onTurnComplete: { [weak self] in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen else { return }
                    if self.pendingPhotoCall != nil || self.awaitingToolAnswer { return }
                    let expectedTurn = self.turnGen
                    self.player.drain {
                        self.queue.async {
                            guard self.sessionGen == sGen, self.turnGen == expectedTurn else { return }
                            if self.phase == .speaking || self.phase == .thinking {
                                self.finishTurn()
                            }
                        }
                    }
                }
            },
            onToolCall: { [weak self] id, name, args in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen, self.phase != .idle else { return }
                    let tGen = self.turnGen
                    if self.phase == .listening {
                        self.sendToGlasses(GlassesCommands.aivsStopCapture())
                        self.setPhase(.thinking)
                    }
                    if name == GeminiLiveClient.toolCapturePhoto {
                        self.sendToGlasses(GlassesCommands.takePhoto())
                        self.currentCaptured = true
                        self.gemini?.sendToolResponse(id: id, name: name, response: ["result": "Photo saved."])
                        self.awaitingToolAnswer = true
                        self.armThinkingTimeout(expectedTurn: tGen)
                        return
                    }
                    if name == GeminiLiveClient.toolTakePhoto {
                        let q = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let finalQ = (q?.isEmpty == false ? q! : (self.heard.isEmpty ? "What am I looking at?" : self.heard))
                        self.pendingPhotoCall = (id, name, finalQ, sGen, tGen)
                        self.sendToGlasses(GlassesCommands.aivsMultiModal(cmd: 1))
                        self.photoTimeoutWork?.cancel()
                        let timeout = DispatchWorkItem { [weak self] in
                            guard let self, self.sessionGen == sGen, self.turnGen == tGen, self.pendingPhotoCall?.id == id else { return }
                            self.pendingPhotoCall = nil
                            self.sendToGlasses(GlassesCommands.aivsMultiModal(cmd: 2))
                            self.gemini?.sendToolResponse(id: id, name: name, response: ["error": "Camera photo timed out"])
                            self.awaitingToolAnswer = true
                            self.armThinkingTimeout(expectedTurn: tGen)
                        }
                        self.photoTimeoutWork = timeout
                        self.queue.asyncAfter(deadline: .now() + 6, execute: timeout)
                        return
                    }
                    self.gemini?.sendToolResponse(id: id, name: name, response: ["error": "Unknown tool \(name)"])
                }
            },
            onClosed: { [weak self] reason in
                self?.queue.async {
                    guard let self, self.sessionGen == sGen else { return }
                    self.log("AI: Gemini closed: \(reason)")
                    self.gemini = nil
                    if self.phase != .idle {
                        self.currentError = reason
                        self.finishTurn()
                    }
                }
            },
            onLog: { [weak self] line in
                self?.log(line)
            }
        )
    }

    private func armListeningTimeout(expectedTurn: UInt64) {
        listeningTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.turnGen == expectedTurn, self.phase == .listening else { return }
            self.log("AI: listening timed out (30s)")
            self.sessionGen &+= 1
            self.gemini?.close()
            self.gemini = nil
            self.finishTurn()
        }
        listeningTimeoutWork = work
        queue.asyncAfter(deadline: .now() + 30, execute: work)
    }

    private func armThinkingTimeout(expectedTurn: UInt64) {
        listeningTimeoutWork?.cancel()
        listeningTimeoutWork = nil
        thinkingTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.turnGen == expectedTurn, self.phase == .thinking else { return }
            self.log("AI: thinking timed out (20s)")
            self.currentError = L("等待 Gemini 回复超时", "Timed out waiting for Gemini")
            self.sessionGen &+= 1
            self.gemini?.close()
            self.gemini = nil
            self.resetPendingToolState()
            self.finishTurn()
        }
        thinkingTimeoutWork = work
        queue.asyncAfter(deadline: .now() + 20, execute: work)
    }

    private func armResponseTimeout(expectedTurn: UInt64) {
        responseTimeoutWork?.cancel()
        // 根据播放器队列剩余未播时长动态放宽超时，避免长回复（>45s）被提前截断
        let timeoutSeconds = max(45.0, min(180.0, player.remainingPlaybackSeconds + 15.0))
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.turnGen == expectedTurn, self.phase == .speaking else { return }
            self.log("AI: speaking turn timed out")
            self.sessionGen &+= 1
            self.gemini?.close()
            self.gemini = nil
            self.player.shutdown()
            self.finishTurn()
        }
        responseTimeoutWork = work
        queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
    }

    private func resetPendingToolState() {
        pendingPhotoCall = nil
        awaitingToolAnswer = false
        photoTimeoutWork?.cancel()
        photoTimeoutWork = nil
    }

    private func cancelTurnTimeouts() {
        listeningTimeoutWork?.cancel()
        listeningTimeoutWork = nil
        thinkingTimeoutWork?.cancel()
        thinkingTimeoutWork = nil
        responseTimeoutWork?.cancel()
        responseTimeoutWork = nil
    }

    private func finishTurn(deactivateAudioSession: Bool = true) {
        cancelTurnTimeouts()
        resetPendingToolState()
        commitTurn()
        player.shutdown(deactivateAudioSession: deactivateAudioSession)
        sendToGlasses(GlassesCommands.aivsStopCapture())
        setPhase(.idle)
        idleCloseWork?.cancel()
        let sGen = sessionGen
        let closeWork = DispatchWorkItem { [weak self] in
            guard let self, self.phase == .idle, self.sessionGen == sGen else { return }
            self.gemini?.close()
            self.gemini = nil
        }
        idleCloseWork = closeWork
        queue.asyncAfter(deadline: .now() + 120, execute: closeWork)
    }

    private func commitTurn() {
        let q = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = said.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty || !a.isEmpty || currentPhoto != nil || currentCaptured || currentError != nil else { return }
        let record = AiTurnRecord(
            timestamp: Date(),
            question: q,
            answer: a,
            photoData: currentPhoto,
            captured: currentCaptured,
            error: currentError
        )
        heard = ""
        said = ""
        currentPhoto = nil
        currentCaptured = false
        currentError = nil
        onTurn(record)
    }

    private func setPhase(_ next: Phase) {
        phase = next
        onPhase(next)
        let (voice, tts): (Int, Int) = {
            switch next {
            case .idle: return (0, 0)
            case .listening: return (2, 0)
            case .thinking: return (3, 2)
            case .speaking: return (3, 1)
            }
        }()
        sendToGlasses(GlassesCommands.aivsStatus(voice: voice, tts: tts))
    }
}

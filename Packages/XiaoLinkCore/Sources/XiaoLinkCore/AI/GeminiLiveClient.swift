import Foundation

/// Gemini Live API WebSocket 客户端（对齐 Android xiaolink GeminiLive.kt，含背压、Header 鉴权与安全关闭保障）
public final class GeminiLiveClient: @unchecked Sendable {
    public struct Config: Sendable {
        public var tools: Bool
        public var googleSearch: Bool
        public var interruptible: Bool
        public var silenceMs: Int?
        public var compression: Bool
        public var resumption: Bool
        public var resumeHandle: String?

        public init(
            tools: Bool = true,
            googleSearch: Bool = false,
            interruptible: Bool = true,
            silenceMs: Int? = nil,
            compression: Bool = false,
            resumption: Bool = false,
            resumeHandle: String? = nil
        ) {
            self.tools = tools
            self.googleSearch = googleSearch
            self.interruptible = interruptible
            self.silenceMs = silenceMs
            self.compression = compression
            self.resumption = resumption
            self.resumeHandle = resumeHandle
        }
    }

    public struct Callbacks {
        public var onReady: () -> Void
        public var onAudio: (_ pcm: Data, _ sampleRate: Int) -> Void
        public var onInputText: (String) -> Void
        public var onOutputText: (String) -> Void
        public var onInterrupted: () -> Void
        public var onTurnComplete: () -> Void
        public var onToolCall: (_ id: String, _ name: String, _ args: [String: Any]) -> Void
        public var onResumption: (String) -> Void
        public var onGoAway: (String) -> Void
        public var onClosed: (String) -> Void
        public var onLog: (String) -> Void

        public init(
            onReady: @escaping () -> Void = {},
            onAudio: @escaping (_ pcm: Data, _ sampleRate: Int) -> Void = { _, _ in },
            onInputText: @escaping (String) -> Void = { _ in },
            onOutputText: @escaping (String) -> Void = { _ in },
            onInterrupted: @escaping () -> Void = {},
            onTurnComplete: @escaping () -> Void = {},
            onToolCall: @escaping (_ id: String, _ name: String, _ args: [String: Any]) -> Void = { _, _, _ in },
            onResumption: @escaping (String) -> Void = { _ in },
            onGoAway: @escaping (String) -> Void = { _ in },
            onClosed: @escaping (String) -> Void = { _ in },
            onLog: @escaping (String) -> Void = { _ in }
        ) {
            self.onReady = onReady
            self.onAudio = onAudio
            self.onInputText = onInputText
            self.onOutputText = onOutputText
            self.onInterrupted = onInterrupted
            self.onTurnComplete = onTurnComplete
            self.onToolCall = onToolCall
            self.onResumption = onResumption
            self.onGoAway = onGoAway
            self.onClosed = onClosed
            self.onLog = onLog
        }
    }

    public static let defaultEndpoint = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
    public static let toolTakePhoto = "take_photo"
    public static let toolCapturePhoto = "capture_photo"

    private static let maxPendingMessages = 50
    private static let maxInFlightAudio = 25 // ~5 秒音频上行背压上限

    private let apiKey: String
    private let model: String
    private let voice: String
    private let systemPrompt: String
    private let config: Config
    private let callbacks: Callbacks
    private let endpointURL: URL

    private let queue = DispatchQueue(label: "com.miglassmod.gemini-live")
    private let stateLock = NSLock()
    private var _isReady = false
    private var _isOpen = false
    private var _videoInFlight = false

    private var session: URLSession?
    private var wsDelegate: WebSocketDelegate?
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var pendingMessages: [String] = []
    private var inFlightAudioCount = 0
    private var useGoogleSearch: Bool
    private var didFallbackFromGoogleSearch = false
    private var lastServerCloseReason: String?
    private var socketGeneration: UInt64 = 0

    private final class WebSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        let onDidClose: (Int, String) -> Void
        let onDidComplete: (Int?, Swift.Error?) -> Void

        init(onDidClose: @escaping (Int, String) -> Void, onDidComplete: @escaping (Int?, Swift.Error?) -> Void) {
            self.onDidClose = onDidClose
            self.onDidComplete = onDidComplete
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            onDidClose(closeCode.rawValue, text)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Swift.Error?) {
            let httpCode = (task.response as? HTTPURLResponse)?.statusCode
            onDidComplete(httpCode, error)
        }
    }

    public var isReady: Bool { stateLock.withLock { _isReady } }
    public var isOpen: Bool { stateLock.withLock { _isOpen } }

    public init(
        apiKey: String,
        model: String,
        voice: String,
        systemPrompt: String,
        config: Config = Config(),
        endpointURL: URL = GeminiLiveClient.defaultEndpoint,
        callbacks: Callbacks
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model
        self.voice = voice
        self.systemPrompt = systemPrompt
        self.config = config
        self.useGoogleSearch = config.googleSearch
        self.endpointURL = endpointURL
        self.callbacks = callbacks
    }

    deinit {
        pingTimer?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
    }

    public func connect() {
        queue.async { [weak self] in
            guard let self else { return }
            let alreadyOpen = self.stateLock.withLock { self._isOpen }
            guard !alreadyOpen else { return }

            self.stateLock.withLock {
                self._isOpen = true
                self._isReady = false
                self._videoInFlight = false
            }
            self.inFlightAudioCount = 0
            self.useGoogleSearch = self.config.googleSearch
            self.didFallbackFromGoogleSearch = false
            self.openSocketLocked()
        }
    }

    private func openSocketLocked() {
        socketGeneration &+= 1
        let gen = socketGeneration
        lastServerCloseReason = nil
        pingTimer?.cancel()
        pingTimer = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil

        let delegate = WebSocketDelegate(
            onDidClose: { [weak self] code, text in
                self?.queue.async {
                    guard let self, self.socketGeneration == gen else { return }
                    let detail = text.isEmpty ? "WS close \(code)" : "WS close \(code): \(text)"
                    self.lastServerCloseReason = detail
                    self.handleClosed(detail, forGeneration: gen)
                }
            },
            onDidComplete: { [weak self] httpCode, error in
                self?.queue.async {
                    guard let self, self.socketGeneration == gen else { return }
                    if let existing = self.lastServerCloseReason {
                        self.handleClosed(existing, forGeneration: gen)
                        return
                    }
                    if let httpCode, httpCode != 101 {
                        self.handleClosed("HTTP \(httpCode): \(error?.localizedDescription ?? "handshake failed")", forGeneration: gen)
                    } else if let error {
                        self.handleClosed("disconnected: \(error.localizedDescription)", forGeneration: gen)
                    }
                }
            }
        )
        self.wsDelegate = delegate

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        self.session = urlSession

        // 通过请求头 x-goog-api-key 鉴权，避免把密钥暴露在 URL query、代理日志或错误对象中
        var req = URLRequest(url: self.endpointURL)
        req.setValue(self.apiKey, forHTTPHeaderField: "x-goog-api-key")
        let ws = urlSession.webSocketTask(with: req)
        self.task = ws
        ws.resume()
        self.receiveNext(ws, generation: gen)
        self.startPing(ws, generation: gen)
        if let setupJson = Self.jsonString(self.buildSetupMessage()) {
            ws.send(.string(setupJson)) { [weak self] error in
                if let error {
                    self?.handleClosed("setup send failed: \(error.localizedDescription)", forGeneration: gen)
                }
            }
        }
    }

    public func sendAudio(_ pcm16k: Data) {
        let msg: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "data": pcm16k.base64EncodedString(),
                    "mimeType": "audio/pcm;rate=16000",
                ],
            ],
        ]
        if let json = Self.jsonString(msg) { send(json, isAudio: true) }
    }

    /// 异步发送视频帧（最多允许 1 帧在途，避免弱网下 JPEG 堆积），无 queue.sync 死锁风险
    @discardableResult
    public func sendVideo(_ jpeg: Data) -> Bool {
        let accepted = stateLock.withLock { () -> Bool in
            guard _isReady, !_videoInFlight else { return false }
            _videoInFlight = true
            return true
        }
        guard accepted else { return false }
        let json = Self.videoMessage(jpeg: jpeg)
        queue.async { [weak self] in
            guard let self else { return }
            guard let ws = self.task, self.isReady else {
                self.stateLock.withLock { self._videoInFlight = false }
                return
            }
            ws.send(.string(json)) { [weak self] error in
                guard let self else { return }
                self.stateLock.withLock { self._videoInFlight = false }
                if let error {
                    self.handleClosed("video send failed: \(error.localizedDescription)")
                }
            }
        }
        return true
    }

    public func sendText(_ text: String) {
        let msg: [String: Any] = [
            "clientContent": [
                "turns": [
                    ["role": "user", "parts": [["text": text]]],
                ],
                "turnComplete": true,
            ],
        ]
        if let json = Self.jsonString(msg) { send(json, isAudio: false) }
    }

    public func sendToolResponse(id: String, name: String, response: [String: Any]) {
        let msg: [String: Any] = [
            "toolResponse": [
                "functionResponses": [
                    ["id": id, "name": name, "response": response],
                ],
            ],
        ]
        if let json = Self.jsonString(msg) { send(json, isAudio: false) }
    }

    public func endAudio() {
        let msg: [String: Any] = ["realtimeInput": ["audioStreamEnd": true]]
        if let json = Self.jsonString(msg) { send(json, isAudio: false) }
    }

    /// 强捕获 self 确保即使调用方立刻把 GeminiLiveClient 置 nil，WebSocket close 帧与 session 释放也必然执行
    public func close() {
        queue.async {
            self.socketGeneration &+= 1
            self.pingTimer?.cancel()
            self.pingTimer = nil
            self.task?.cancel(with: .normalClosure, reason: Data("bye".utf8))
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            self.wsDelegate = nil
            self.stateLock.withLock {
                self._isReady = false
                self._isOpen = false
                self._videoInFlight = false
            }
            self.inFlightAudioCount = 0
            self.pendingMessages.removeAll()
        }
    }

    private func send(_ text: String, isAudio: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.isReady, let ws = self.task {
                if isAudio {
                    guard self.inFlightAudioCount < Self.maxInFlightAudio else { return }
                    self.inFlightAudioCount += 1
                    ws.send(.string(text)) { [weak self] error in
                        self?.queue.async {
                            guard let self else { return }
                            self.inFlightAudioCount = max(0, self.inFlightAudioCount - 1)
                            if let error {
                                self.handleClosed("audio send failed: \(error.localizedDescription)")
                            }
                        }
                    }
                } else {
                    ws.send(.string(text)) { [weak self] error in
                        if let error {
                            self?.handleClosed("message send failed: \(error.localizedDescription)")
                        }
                    }
                }
            } else if self.isOpen {
                if self.pendingMessages.count >= Self.maxPendingMessages {
                    self.pendingMessages.removeFirst()
                }
                self.pendingMessages.append(text)
            }
        }
    }

    private func startPing(_ ws: URLSessionWebSocketTask, generation gen: UInt64) {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self, weak ws] in
            guard let self, let ws, self.isOpen, self.socketGeneration == gen else { return }
            ws.sendPing { error in
                if let error {
                    self.handleClosed("ping failed: \(error.localizedDescription)", forGeneration: gen)
                }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func receiveNext(_ ws: URLSessionWebSocketTask, generation gen: UInt64) {
        ws.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleMessage(text)
                    }
                @unknown default:
                    break
                }
                self.receiveNext(ws, generation: gen)
            case .failure(let error):
                self.queue.async {
                    guard self.socketGeneration == gen else { return }
                    let reason = self.lastServerCloseReason ?? "disconnected: \(error.localizedDescription)"
                    self.handleClosed(reason, forGeneration: gen)
                }
            }
        }
    }

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }

        if msg["setupComplete"] != nil {
            queue.async { [weak self] in
                guard let self, self.isOpen else { return }
                self.stateLock.withLock { self._isReady = true }
                let queued = self.pendingMessages
                self.pendingMessages.removeAll()
                queued.forEach { item in
                    self.task?.send(.string(item)) { [weak self] error in
                        if let error {
                            self?.handleClosed("queued send failed: \(error.localizedDescription)")
                        }
                    }
                }
                self.callbacks.onReady()
            }
        }

        if let goAway = msg["goAway"] as? [String: Any] {
            callbacks.onGoAway("\(goAway)")
        }

        if let resume = msg["sessionResumptionUpdate"] as? [String: Any],
           let resumable = resume["resumable"] as? Bool, resumable,
           let handle = resume["newHandle"] as? String, !handle.isEmpty {
            callbacks.onResumption(handle)
        }

        if let toolCall = msg["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]] {
            for call in calls {
                let id = call["id"] as? String ?? ""
                let name = call["name"] as? String ?? ""
                let args = call["args"] as? [String: Any] ?? [:]
                callbacks.onToolCall(id, name, args)
            }
        }

        guard let content = msg["serverContent"] as? [String: Any] else { return }
        if let input = (content["inputTranscription"] as? [String: Any])?["text"] as? String, !input.isEmpty {
            callbacks.onInputText(input)
        }
        if let output = (content["outputTranscription"] as? [String: Any])?["text"] as? String, !output.isEmpty {
            callbacks.onOutputText(output)
        }
        if let modelTurn = content["modelTurn"] as? [String: Any],
           let parts = modelTurn["parts"] as? [[String: Any]] {
            for part in parts {
                guard let inline = part["inlineData"] as? [String: Any],
                      let mime = inline["mimeType"] as? String, mime.hasPrefix("audio/pcm"),
                      let b64 = inline["data"] as? String,
                      let pcm = Data(base64Encoded: b64) else { continue }
                let rate = Self.parseSampleRate(mime) ?? 24_000
                callbacks.onAudio(pcm, rate)
            }
        }
        if (content["interrupted"] as? Bool) == true {
            callbacks.onInterrupted()
        }
        if (content["turnComplete"] as? Bool) == true {
            callbacks.onTurnComplete()
        }
    }

    private func handleClosed(_ reason: String, forGeneration gen: UInt64? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if let gen, self.socketGeneration != gen { return }
            let finalReason = self.lastServerCloseReason ?? reason

            // 若开启了 googleSearch 却在 setupComplete 前被服务端拒连（非 Key 鉴权错误），自动降级去掉 googleSearch 立即重连一次
            let isAuthError = finalReason.localizedCaseInsensitiveContains("api key")
                || finalReason.contains("HTTP 401")
                || finalReason.contains("HTTP 403")
            if self.isOpen && !self.isReady && self.useGoogleSearch && !self.didFallbackFromGoogleSearch && !isAuthError {
                self.useGoogleSearch = false
                self.didFallbackFromGoogleSearch = true
                self.callbacks.onLog("Gemini Live: 服务端拒绝 googleSearch（\(finalReason)），已自动降级重连")
                self.openSocketLocked()
                return
            }

            let wasOpen = self.stateLock.withLock { () -> Bool in
                guard self._isOpen else { return false }
                self._isOpen = false
                self._isReady = false
                self._videoInFlight = false
                return true
            }
            guard wasOpen else { return }
            self.pingTimer?.cancel()
            self.pingTimer = nil
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            self.wsDelegate = nil
            self.inFlightAudioCount = 0
            self.pendingMessages.removeAll()
            self.callbacks.onClosed(finalReason)
        }
    }

    internal func buildSetupMessage() -> [String: Any] {
        var genCfg: [String: Any] = ["responseModalities": ["AUDIO"]]
        if !voice.trimmingCharacters(in: .whitespaces).isEmpty {
            genCfg["speechConfig"] = [
                "voiceConfig": [
                    "prebuiltVoiceConfig": ["voiceName": voice.trimmingCharacters(in: .whitespaces)],
                ],
            ]
        }
        var setup: [String: Any] = [
            "model": "models/\(model)",
            "generationConfig": genCfg,
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "inputAudioTranscription": [:],
            "outputAudioTranscription": [:],
        ]
        if !config.interruptible || config.silenceMs != nil {
            var rt: [String: Any] = [:]
            if !config.interruptible { rt["activityHandling"] = "NO_INTERRUPTION" }
            if let ms = config.silenceMs { rt["automaticActivityDetection"] = ["silenceDurationMs": ms] }
            setup["realtimeInputConfig"] = rt
        }
        if config.compression {
            setup["contextWindowCompression"] = ["slidingWindow": [:]]
        }
        if config.resumption {
            var res: [String: Any] = [:]
            if let h = config.resumeHandle, !h.isEmpty { res["handle"] = h }
            setup["sessionResumption"] = res
        }
        var toolEntries: [[String: Any]] = []
        if useGoogleSearch {
            toolEntries.append(["googleSearch": [String: Any]()])
        }
        if config.tools {
            toolEntries.append([
                "functionDeclarations": [
                    [
                        "name": Self.toolTakePhoto,
                        "description": "Takes a new photo with the camera on the user's glasses, from the user's point of view, and answers a question about it. Call it every time the question needs to see what the user is looking at now.",
                        "parameters": [
                            "type": "OBJECT",
                            "properties": [
                                "question": ["type": "STRING", "description": "The user's question about the photo."],
                            ],
                            "required": ["question"],
                        ],
                    ],
                    [
                        "name": Self.toolCapturePhoto,
                        "description": "Takes a full-resolution photo with the glasses camera and saves it to the glasses storage.",
                    ],
                ],
            ])
        }
        if !toolEntries.isEmpty {
            setup["tools"] = toolEntries
        }
        return ["setup": setup]
    }

    public static func videoMessage(jpeg: Data) -> String {
        #"{"realtimeInput":{"video":{"mimeType":"image/jpeg","data":"\#(jpeg.base64EncodedString())"}}}"#
    }

    private static func jsonString(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func parseSampleRate(_ mime: String) -> Int? {
        guard let range = mime.range(of: "rate=") else { return nil }
        let digits = mime[range.upperBound...].prefix(while: { $0.isNumber })
        return Int(digits)
    }
}

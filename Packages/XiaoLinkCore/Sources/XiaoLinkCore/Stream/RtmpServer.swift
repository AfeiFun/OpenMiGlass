import Foundation
import Network
import Security

/// 基于 Network.framework (NWListener) 的单推流 RTMP 接收服务端（含内存上限、流令牌鉴权、握手超时与端口释放保障）
public final class RtmpServer: @unchecked Sendable {
    public struct Callbacks {
        public var onLog: (String) -> Void
        public var onReady: (_ port: UInt16) -> Void
        public var onFailed: (_ error: String) -> Void
        public var onPublish: (_ client: String, _ app: String, _ stream: String) -> Void
        public var onMetadata: ([String: Any?]) -> Void
        public var onVideo: (_ timestamp: UInt32, _ data: Data) -> Void
        public var onAudio: (_ timestamp: UInt32, _ data: Data) -> Void
        public var onDisconnect: () -> Void

        public init(
            onLog: @escaping (String) -> Void = { _ in },
            onReady: @escaping (_ port: UInt16) -> Void = { _ in },
            onFailed: @escaping (_ error: String) -> Void = { _ in },
            onPublish: @escaping (_ client: String, _ app: String, _ stream: String) -> Void = { _, _, _ in },
            onMetadata: @escaping ([String: Any?]) -> Void = { _ in },
            onVideo: @escaping (_ timestamp: UInt32, _ data: Data) -> Void = { _, _ in },
            onAudio: @escaping (_ timestamp: UInt32, _ data: Data) -> Void = { _, _ in },
            onDisconnect: @escaping () -> Void = {}
        ) {
            self.onLog = onLog
            self.onReady = onReady
            self.onFailed = onFailed
            self.onPublish = onPublish
            self.onMetadata = onMetadata
            self.onVideo = onVideo
            self.onAudio = onAudio
            self.onDisconnect = onDisconnect
        }
    }

    public static let defaultPort: UInt16 = 1935

    private let port: UInt16
    private let expectedStream: String?
    private let callbacks: Callbacks
    private let queue = DispatchQueue(label: "com.miglassmod.rtmp-server")
    private let stateLock = NSLock()
    private var _isRunning = false
    private var _boundPort: UInt16 = 0

    private var listener: NWListener?
    private var stopCompletions: [() -> Void] = []
    private var activeSession: Session?
    private var pendingSessions: [Session] = []

    public var isRunning: Bool { stateLock.withLock { _isRunning } }
    public var boundPort: UInt16 { stateLock.withLock { _boundPort } }

    public init(port: UInt16 = RtmpServer.defaultPort, expectedStream: String? = nil, callbacks: Callbacks) {
        self.port = port
        self.expectedStream = expectedStream
        self.callbacks = callbacks
    }

    deinit {
        listener?.cancel()
        activeSession?.stop()
        pendingSessions.forEach { $0.stop() }
    }

    public func start() throws {
        var existing: NWListener?
        queue.sync { existing = self.listener }
        guard existing == nil else { return }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
        }
        let nwPort: NWEndpoint.Port = (port == 0) ? .any : NWEndpoint.Port(rawValue: port)!
        let l = try NWListener(using: params, on: nwPort)

        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else {
                l?.cancel()
                return
            }
            switch state {
            case .ready:
                let actualPort = l?.port?.rawValue ?? self.port
                self.stateLock.withLock {
                    self._isRunning = true
                    self._boundPort = actualPort
                }
                self.callbacks.onLog("RTMP: listening on :\(actualPort)")
                self.callbacks.onReady(actualPort)
            case .waiting(let err):
                self.callbacks.onLog("RTMP: waiting (\(err.localizedDescription))")
            case .failed(let err):
                self.stateLock.withLock {
                    self._isRunning = false
                    self._boundPort = 0
                }
                if self.listener === l {
                    self.listener = nil
                }
                l?.cancel()
                self.callbacks.onLog("RTMP: listen failed: \(err.localizedDescription)")
                self.callbacks.onFailed(err.localizedDescription)
            case .cancelled:
                self.stateLock.withLock {
                    self._isRunning = false
                    self._boundPort = 0
                }
                if self.listener === l {
                    self.listener = nil
                }
                self.callbacks.onLog("RTMP: stopped")
                self.flushStopCompletions()
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        queue.sync {
            self.listener = l
        }
        l.start(queue: queue)
    }

    /// 强捕获 self 确保即使调用方立刻将 RtmpServer 置 nil，监听套接字与会话也必定释放；completion 在 NWListener 真正 cancelled 后触发
    public func stop(completion: (() -> Void)? = nil) {
        queue.async {
            self.activeSession?.stop()
            self.activeSession = nil
            self.pendingSessions.forEach { $0.stop() }
            self.pendingSessions.removeAll()
            self.stateLock.withLock {
                self._isRunning = false
                self._boundPort = 0
            }
            guard let l = self.listener else {
                completion?()
                return
            }
            if let completion {
                self.stopCompletions.append(completion)
                // 兜底超时防止异常状态导致回调永不触发
                self.queue.asyncAfter(deadline: .now() + 1.0) {
                    self.flushStopCompletions()
                }
            }
            l.newConnectionHandler = nil
            l.cancel()
        }
    }

    private func flushStopCompletions() {
        guard !stopCompletions.isEmpty else { return }
        let cbs = stopCompletions
        stopCompletions.removeAll()
        cbs.forEach { $0() }
    }

    /// 供回归测试模拟 iOS 后台挂起后系统回收监听套接字触发的 .failed(ECONNABORTED)
    internal func simulateListenerFailureForTesting(_ message: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.withLock {
                self._isRunning = false
                self._boundPort = 0
            }
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil
            self.callbacks.onFailed(message)
        }
    }

    private func accept(_ conn: NWConnection) {
        // 限制并发未授权连接数，且不踢掉正在推流的 activeSession（仅当 publish 鉴权通过后才替换）
        while pendingSessions.count >= 4 {
            let oldest = pendingSessions.removeFirst()
            oldest.stop()
        }

        let peer: String
        switch conn.endpoint {
        case .hostPort(let host, _):
            peer = "\(host)"
        default:
            peer = "client"
        }
        callbacks.onLog("RTMP: incoming connection from \(peer)")

        let session = Session(
            connection: conn,
            peer: peer,
            expectedStream: expectedStream,
            queue: queue,
            callbacks: callbacks,
            onAuthorizedPublish: { [weak self] authorized, app, stream in
                guard let self else { return }
                self.pendingSessions.removeAll { $0 === authorized }
                if let old = self.activeSession, old !== authorized {
                    old.stop()
                }
                self.activeSession = authorized
                self.callbacks.onPublish(peer, app, stream)
            },
            onEnded: { [weak self] closed in
                guard let self else { return }
                self.pendingSessions.removeAll { $0 === closed }
                if self.activeSession === closed {
                    self.activeSession = nil
                    self.callbacks.onDisconnect()
                }
            }
        )
        pendingSessions.append(session)
        session.start()
    }

    // MARK: - Connection State Machine

    private final class Session {
        private static let maxChunkStreams = 16
        private static let maxMessageBytes = 2 << 20        // 2 MB 单消息上限
        private static let maxControlMessageBytes = 64 << 10 // 64 KB 命令/元数据上限
        private static let maxTotalPendingBytes = 4 << 20    // 4 MB 所有未完成消息总上限
        private static let maxReserveChunk = 64 << 10
        private static let bufferCompactThreshold = 64 << 10

        private enum Phase {
            case waitC0C1
            case waitC2
            case chunks
        }

        private final class ChunkState {
            var timestamp: UInt32 = 0
            var delta: UInt32 = 0
            var length = 0
            var type: UInt8 = 0
            var streamId: UInt32 = 0
            var extended = false
            var received = 0
            var payload = Data()
        }

        private let connection: NWConnection
        private let peer: String
        private let expectedStream: String?
        private let queue: DispatchQueue
        private let callbacks: Callbacks
        private let onAuthorizedPublish: (Session, String, String) -> Void
        private let onEnded: (Session) -> Void

        private var phase: Phase = .waitC0C1
        private var buffer: [UInt8] = []
        private var readOffset = 0
        private var bytesRead: UInt64 = 0
        private var chunks: [Int: ChunkState] = [:]
        private var totalPendingPayloadBytes = 0
        private var inChunkSize = 128
        private var outChunkSize = 128
        private var ackWindow: UInt64 = 0
        private var lastAck: UInt64 = 0
        private var appName = ""
        private var published = false
        private var stopped = false
        private var handshakeTimeout: DispatchWorkItem?

        private var availableBytes: Int { buffer.count - readOffset }

        init(
            connection: NWConnection,
            peer: String,
            expectedStream: String?,
            queue: DispatchQueue,
            callbacks: Callbacks,
            onAuthorizedPublish: @escaping (Session, String, String) -> Void,
            onEnded: @escaping (Session) -> Void
        ) {
            self.connection = connection
            self.peer = peer
            self.expectedStream = expectedStream
            self.queue = queue
            self.callbacks = callbacks
            self.onAuthorizedPublish = onAuthorizedPublish
            self.onEnded = onEnded
        }

        func start() {
            // 5 秒内未完成握手则自动断开（防慢速连接占槽）
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.stopped, self.phase != .chunks else { return }
                self.callbacks.onLog("RTMP: handshake timeout from \(self.peer)")
                self.finish()
            }
            handshakeTimeout = timeout
            queue.asyncAfter(deadline: .now() + 5, execute: timeout)

            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.readNext()
                case .failed(let err):
                    self.callbacks.onLog("RTMP: connection failed (\(err.localizedDescription))")
                    self.finish()
                case .cancelled:
                    self.finish()
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        func stop() {
            guard !stopped else { return }
            stopped = true
            handshakeTimeout?.cancel()
            handshakeTimeout = nil
            connection.cancel()
        }

        private func finish() {
            guard !stopped else { return }
            stopped = true
            handshakeTimeout?.cancel()
            handshakeTimeout = nil
            connection.cancel()
            onEnded(self)
        }

        private func consume(_ count: Int) {
            readOffset += count
            if readOffset >= buffer.count {
                buffer.removeAll(keepingCapacity: true)
                readOffset = 0
            } else if readOffset >= Self.bufferCompactThreshold {
                buffer.removeFirst(readOffset)
                readOffset = 0
            }
        }

        private func readNext() {
            guard !stopped else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self, !self.stopped else { return }
                if let data, !data.isEmpty {
                    guard self.availableBytes + data.count <= Self.maxTotalPendingBytes else {
                        self.callbacks.onLog("RTMP: receive buffer limit exceeded")
                        self.finish()
                        return
                    }
                    self.buffer.append(contentsOf: data)
                    self.bytesRead += UInt64(data.count)
                    if !self.processBuffer() {
                        self.finish()
                        return
                    }
                    if self.ackWindow > 0 && self.bytesRead - self.lastAck >= self.ackWindow {
                        self.lastAck = self.bytesRead
                        self.sendMessage(csid: 2, type: 3, streamId: 0, payload: Self.be32(UInt32(self.bytesRead & 0xFFFF_FFFF)))
                    }
                }
                if isComplete || error != nil {
                    self.finish()
                    return
                }
                self.readNext()
            }
        }

        /// Returns false if protocol violation requires closing the connection.
        private func processBuffer() -> Bool {
            while !stopped {
                switch phase {
                case .waitC0C1:
                    guard availableBytes >= 1537 else { return true }
                    let version = buffer[readOffset]
                    if version != 3 {
                        callbacks.onLog("RTMP: handshake version \(version)")
                    }
                    let c1 = Data(buffer[(readOffset + 1)..<(readOffset + 1537)])
                    consume(1537)

                    var s1 = [UInt8](repeating: 0, count: 1536)
                    _ = SecRandomCopyBytes(kSecRandomDefault, 1536, &s1)
                    for i in 0..<8 { s1[i] = 0 }

                    var reply = Data(capacity: 1 + 1536 + 1536)
                    reply.append(3)
                    reply.append(contentsOf: s1)
                    reply.append(c1)
                    sendRaw(reply)
                    phase = .waitC2

                case .waitC2:
                    guard availableBytes >= 1536 else { return true }
                    consume(1536)
                    phase = .chunks
                    handshakeTimeout?.cancel()
                    handshakeTimeout = nil

                case .chunks:
                    guard let consumed = tryReadChunk() else { return false }
                    if !consumed { return true }
                }
            }
            return false
        }

        /// Returns true if a chunk was consumed, false if waiting for more bytes, nil on fatal protocol error.
        private func tryReadChunk() -> Bool? {
            let start = readOffset
            let end = buffer.count
            guard start < end else { return false }

            var offset = start
            let first = buffer[offset]
            offset += 1
            let fmt = Int(first >> 6)
            let rawId = Int(first & 0x3F)
            let csid: Int
            switch rawId {
            case 0:
                guard offset + 1 <= end else { return false }
                csid = 64 + Int(buffer[offset])
                offset += 1
            case 1:
                guard offset + 2 <= end else { return false }
                csid = 64 + Int(buffer[offset]) + Int(buffer[offset + 1]) * 256
                offset += 2
            default:
                csid = rawId
            }

            let c: ChunkState
            if let existing = chunks[csid] {
                c = existing
            } else {
                guard chunks.count < Self.maxChunkStreams else {
                    callbacks.onLog("RTMP: too many chunk streams (\(chunks.count))")
                    return nil
                }
                let created = ChunkState()
                chunks[csid] = created
                c = created
            }

            var newTimestamp = c.timestamp
            var newDelta = c.delta
            var newLength = c.length
            var newType = c.type
            var newStreamId = c.streamId
            var newExtended = c.extended
            var newReceived = c.received

            switch fmt {
            case 0:
                guard offset + 11 <= end else { return false }
                let ts = Self.u24(buffer, offset)
                newLength = Int(Self.u24(buffer, offset + 3))
                newType = buffer[offset + 6]
                newStreamId = UInt32(buffer[offset + 7]) | (UInt32(buffer[offset + 8]) << 8) | (UInt32(buffer[offset + 9]) << 16) | (UInt32(buffer[offset + 10]) << 24)
                offset += 11
                newExtended = (ts == 0xFF_FFFF)
                if newExtended {
                    guard offset + 4 <= end else { return false }
                    newTimestamp = Self.u32be(buffer, offset)
                    offset += 4
                } else {
                    newTimestamp = ts
                }
                newDelta = 0
                newReceived = 0

            case 1:
                guard offset + 7 <= end else { return false }
                let d = Self.u24(buffer, offset)
                newLength = Int(Self.u24(buffer, offset + 3))
                newType = buffer[offset + 6]
                offset += 7
                newExtended = (d == 0xFF_FFFF)
                if newExtended {
                    guard offset + 4 <= end else { return false }
                    newDelta = Self.u32be(buffer, offset)
                    offset += 4
                } else {
                    newDelta = d
                }
                newTimestamp = newTimestamp &+ newDelta
                newReceived = 0

            case 2:
                guard offset + 3 <= end else { return false }
                let d = Self.u24(buffer, offset)
                offset += 3
                newExtended = (d == 0xFF_FFFF)
                if newExtended {
                    guard offset + 4 <= end else { return false }
                    newDelta = Self.u32be(buffer, offset)
                    offset += 4
                } else {
                    newDelta = d
                }
                newTimestamp = newTimestamp &+ newDelta
                newReceived = 0

            default:
                var ext: UInt32?
                if newExtended {
                    guard offset + 4 <= end else { return false }
                    ext = Self.u32be(buffer, offset)
                    offset += 4
                }
                if newReceived == 0 {
                    if let ext { newDelta = ext }
                    newTimestamp = newTimestamp &+ newDelta
                }
            }

            let isControlOrAmf = (newType == 15 || newType == 17 || newType == 18 || newType == 20)
            let maxAllowed = isControlOrAmf ? Self.maxControlMessageBytes : Self.maxMessageBytes
            guard (0...maxAllowed).contains(newLength) else {
                callbacks.onLog("RTMP: message too large (\(newLength) B, type=\(newType))")
                return nil
            }
            let chunkBytes = min(inChunkSize, newLength - newReceived)
            guard offset + chunkBytes <= end else { return false }

            // Header + payload complete; commit state
            c.timestamp = newTimestamp
            c.delta = newDelta
            c.length = newLength
            c.type = newType
            c.streamId = newStreamId
            c.extended = newExtended
            if newReceived == 0 {
                totalPendingPayloadBytes = max(0, totalPendingPayloadBytes - c.payload.count)
                c.payload = Data()
                c.payload.reserveCapacity(min(newLength, Self.maxReserveChunk))
            }
            guard totalPendingPayloadBytes + chunkBytes <= Self.maxTotalPendingBytes else {
                callbacks.onLog("RTMP: total pending message bytes limit exceeded")
                return nil
            }
            c.payload.append(contentsOf: buffer[offset..<(offset + chunkBytes)])
            totalPendingPayloadBytes += chunkBytes
            c.received = newReceived + chunkBytes
            consume((offset - start) + chunkBytes)

            if c.received >= c.length {
                let completed = c.payload
                totalPendingPayloadBytes = max(0, totalPendingPayloadBytes - completed.count)
                c.payload = Data()
                c.received = 0
                if !handleMessage(type: c.type, streamId: c.streamId, timestamp: c.timestamp, data: completed) {
                    return nil
                }
            }
            return true
        }

        /// Returns false if connection should be closed (e.g. unauthorized stream).
        private func handleMessage(type: UInt8, streamId: UInt32, timestamp: UInt32, data: Data) -> Bool {
            switch type {
            case 1: // Set Chunk Size
                guard data.count >= 4 else { return true }
                let size = Int(Self.u32be([UInt8](data), 0) & 0x7FFF_FFFF)
                inChunkSize = max(1, min(Self.maxMessageBytes, size))
            case 5: // Window Acknowledgement Size
                guard data.count >= 4 else { return true }
                ackWindow = UInt64(Self.u32be([UInt8](data), 0))
            case 8:
                if published { callbacks.onAudio(timestamp, data) }
            case 9:
                if published { callbacks.onVideo(timestamp, data) }
            case 15:
                if published { handleMetadata(Amf0.decode(data, offset: 1)) }
            case 17:
                return handleCommand(Amf0.decode(data, offset: 1))
            case 18:
                if published { handleMetadata(Amf0.decode(data)) }
            case 20:
                return handleCommand(Amf0.decode(data))
            default:
                break
            }
            return true
        }

        private func handleMetadata(_ values: [Any?]) {
            let trimmed = (values.first as? String) == "@setDataFrame" ? Array(values.dropFirst()) : values
            if (trimmed.first as? String) == "onMetaData", trimmed.count > 1,
               let dict = trimmed[1] as? [String: Any?] {
                callbacks.onMetadata(dict)
            }
        }

        private func handleCommand(_ v: [Any?]) -> Bool {
            guard let name = v.first as? String else { return true }
            let txn = (v.count > 1 ? v[1] as? Double : nil) ?? 0.0
            switch name {
            case "connect":
                if v.count > 2, let obj = v[2] as? [String: Any?] {
                    appName = (obj["app"] as? String) ?? ""
                }
                sendMessage(csid: 2, type: 5, streamId: 0, payload: Self.be32(2_500_000))
                var peerBw = Self.be32(2_500_000)
                peerBw.append(2)
                sendMessage(csid: 2, type: 6, streamId: 0, payload: peerBw)
                sendMessage(csid: 2, type: 1, streamId: 0, payload: Self.be32(4096))
                outChunkSize = 4096
                let result = Amf0.encode([
                    "_result", txn,
                    ["fmsVer": "FMS/3,0,1,123", "capabilities": 31] as [String: Any?],
                    ["level": "status", "code": "NetConnection.Connect.Success", "description": "Connection succeeded.", "objectEncoding": 0] as [String: Any?],
                ])
                sendMessage(csid: 3, type: 20, streamId: 0, payload: result)

            case "createStream":
                sendMessage(csid: 3, type: 20, streamId: 0, payload: Amf0.encode(["_result", txn, nil, 1]))

            case "publish":
                let stream = (v.count > 3 ? v[3] as? String : nil) ?? ""
                // 校验流名（忽略 query 参数部分），拒绝局域网内非授权探测或伪造推流
                let baseStream = stream.split(separator: "?").first.map(String.init) ?? stream
                if let expected = expectedStream, !expected.isEmpty, baseStream != expected {
                    callbacks.onLog("RTMP: rejected unauthorized stream '\(baseStream)' from \(peer)")
                    return false
                }
                published = true
                sendMessage(csid: 2, type: 4, streamId: 0, payload: Data([0, 0, 0, 0, 0, 1]))
                let status = Amf0.encode([
                    "onStatus", 0, nil,
                    ["level": "status", "code": "NetStream.Publish.Start", "description": "Start publishing"] as [String: Any?],
                ])
                sendMessage(csid: 5, type: 20, streamId: 1, payload: status)
                callbacks.onLog("RTMP: publish started app=\(appName) stream=\(baseStream)")
                onAuthorizedPublish(self, appName, baseStream)

            case "releaseStream", "FCPublish", "FCUnpublish", "deleteStream", "_checkbw":
                break
            default:
                callbacks.onLog("RTMP: command \(name)")
            }
            return true
        }

        private func sendMessage(csid: UInt8, type: UInt8, streamId: UInt32, payload: Data) {
            var out = Data(capacity: 12 + payload.count + (payload.count / outChunkSize))
            out.append(csid)
            out.append(contentsOf: [0, 0, 0])
            out.append(UInt8((payload.count >> 16) & 0xFF))
            out.append(UInt8((payload.count >> 8) & 0xFF))
            out.append(UInt8(payload.count & 0xFF))
            out.append(type)
            out.append(UInt8(streamId & 0xFF))
            out.append(UInt8((streamId >> 8) & 0xFF))
            out.append(UInt8((streamId >> 16) & 0xFF))
            out.append(UInt8((streamId >> 24) & 0xFF))
            let bytes = [UInt8](payload)
            var p = 0
            while p < bytes.count {
                if p > 0 { out.append(0xC0 | csid) }
                let n = min(outChunkSize, bytes.count - p)
                out.append(contentsOf: bytes[p..<(p + n)])
                p += n
            }
            sendRaw(out)
        }

        private func sendRaw(_ data: Data) {
            guard !stopped else { return }
            connection.send(content: data, completion: .idempotent)
        }

        private static func u24(_ b: [UInt8], _ o: Int) -> UInt32 {
            (UInt32(b[o]) << 16) | (UInt32(b[o + 1]) << 8) | UInt32(b[o + 2])
        }

        private static func u32be(_ b: [UInt8], _ o: Int) -> UInt32 {
            (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
        }

        private static func be32(_ v: UInt32) -> Data {
            Data([UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
    }
}

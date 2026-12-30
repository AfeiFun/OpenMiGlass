import Foundation
import Network
import Observation

/// 局域网内发现的另一台运行同款应用的设备
public struct HandoffPeer: Identifiable, Equatable, Sendable {
    public let peerId: String
    public let name: String
    /// "macOS" / "iOS"
    public let platform: String
    public var id: String { peerId }

    public init(peerId: String, name: String, platform: String) {
        self.peerId = peerId
        self.name = name
        self.platform = platform
    }
}

/// `release` 请求（单行 JSON，`\n` 结尾）
struct HandoffRequest: Codable, Equatable {
    static let releaseAction = "release"

    var action: String
    var fromPeerId: String
    /// 仅用于展示，不在签名范围内；使用前必须经过 `HandoffText.sanitizedName`
    var fromName: String
    var ts: Int64
    var nonce: String
    var sig: String

    static func signedRelease(
        key: Data,
        fromPeerId: String,
        fromName: String,
        ts: Int64,
        nonce: String = HandoffAuth.randomNonce()
    ) -> HandoffRequest {
        HandoffRequest(
            action: releaseAction,
            fromPeerId: fromPeerId,
            fromName: fromName,
            ts: ts,
            nonce: nonce,
            sig: HandoffAuth.signature(key: key, action: releaseAction, fromPeerId: fromPeerId, ts: ts, nonce: nonce)
        )
    }

    func encodedLine() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0A)
        return data
    }
}

struct HandoffResponse: Codable, Equatable {
    var ok: Bool
    var peerId: String?
    var name: String?
    var error: String?

    func encodedLine() -> Data {
        var data = (try? JSONEncoder().encode(self)) ?? Data(#"{"ok":false}"#.utf8)
        data.append(0x0A)
        return data
    }
}

enum HandoffText {
    /// 对端名称来自网络：去掉控制字符与换行（防日志伪造）并限长
    static func sanitizedName(_ raw: String?) -> String {
        let scalars = (raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        let clean = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? L("未知设备", "Unknown device") : String(clean.prefix(48))
    }
}

/// 请求签名与验签：以眼镜的 16 字节 encrypt_key 作为两端共享密钥，附带时间窗口与 nonce 防重放
struct HandoffAuth {
    static let maxClockSkewSeconds: Int64 = 60
    /// 时间窗口两侧各 60s，同一请求最长可在 120s 内通过时间校验，nonce 需至少记住同样长的时间
    static let nonceLifetimeSeconds: Int64 = 120

    enum Rejection: Equatable {
        case missingKey, malformed, badSignature, fromSelf, expired, replayed
    }

    private var seenNonces: [String: Int64] = [:]

    static func randomNonce() -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &rng)) }.joined()
    }

    /// 仅接受恰好 16 字节的 encrypt_key
    static func rawKey(fromHex hex: String) -> Data? {
        guard let key = Proto.fromHex(hex.trimmingCharacters(in: .whitespacesAndNewlines)), key.count == 16 else { return nil }
        return key
    }

    static func signature(key: Data, action: String, fromPeerId: String, ts: Int64, nonce: String) -> String {
        WearCrypto.hmac(key: key, input: Data("\(action)|\(fromPeerId)|\(ts)|\(nonce)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 返回 nil 表示通过。只有验签通过的请求才会登记 nonce，未授权流量无法撑大缓存
    mutating func verify(_ request: HandoffRequest, key: Data?, selfPeerId: String, now: Int64) -> Rejection? {
        guard let key, key.count == 16 else { return .missingKey }
        guard request.action == HandoffRequest.releaseAction,
              !request.fromPeerId.isEmpty,
              (16...128).contains(request.nonce.utf8.count),
              request.nonce.allSatisfy(\.isHexDigit)
        else { return .malformed }

        let expected = Self.signature(
            key: key,
            action: request.action,
            fromPeerId: request.fromPeerId,
            ts: request.ts,
            nonce: request.nonce
        )
        guard WearCrypto.constantTimeEquals(Data(expected.utf8), Data(request.sig.lowercased().utf8)) else { return .badSignature }
        guard request.fromPeerId != selfPeerId else { return .fromSelf }
        // 不用 abs(now - ts)：ts 来自网络，极端值会触发整数溢出崩溃
        guard request.ts >= now - Self.maxClockSkewSeconds, request.ts <= now + Self.maxClockSkewSeconds else { return .expired }

        seenNonces = seenNonces.filter { now - $0.value <= Self.nonceLifetimeSeconds }
        guard seenNonces[request.nonce] == nil else { return .replayed }
        seenNonces[request.nonce] = now
        return nil
    }
}

/// Mac ↔ iPhone 局域网接力协调器：Bonjour 互相发现，并以签名请求通知对端让出眼镜。
/// 全部 Network.framework 回调都投递到主队列，因此状态统一由 MainActor 保护，无需额外加锁。
@MainActor
@Observable
public final class DeviceHandoffCoordinator {
    public nonisolated static let serviceType = "_openmiglass._tcp"

    /// 当前局域网内在线的其他设备（不含自己）
    public private(set) var discoveredPeers: [HandoffPeer] = []
    /// 已 start 且未 stop（监听/发现短暂失败时会自动重建，期间仍为 true）
    public private(set) var isRunning = false

    @ObservationIgnored public let peerId: String
    @ObservationIgnored public let deviceName: String
    @ObservationIgnored public let platform: String
    @ObservationIgnored public var onLog: ((String) -> Void)?

    /// 测试可注入时钟
    @ObservationIgnored var now: () -> Int64 = { Int64(Date().timeIntervalSince1970) }

    @ObservationIgnored private var keyProvider: (@MainActor () -> String)?
    @ObservationIgnored private var onRemoteReleaseRequested: (@Sendable (_ fromName: String) async -> Void)?
    /// nonce 记录跨 stop/start 保留，避免重启监听后旧请求可被重放
    @ObservationIgnored private var auth = HandoffAuth()
    @ObservationIgnored private var isLoopbackOnly = false
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var peerEndpoints: [String: NWEndpoint] = [:]
    @ObservationIgnored private var inbound: [InboundSession] = []
    @ObservationIgnored private var outbound: [OutboundRequest] = []

    private static let maxInboundSessions = 8
    fileprivate nonisolated static let maxLineBytes = 4096
    private static let inboundReadTimeoutSeconds: TimeInterval = 5
    private static let restartDelaySeconds: Double = 3

    public init(deviceName: String, platform: String = DeviceHandoffCoordinator.currentPlatform) {
        // 每次启动随机生成且不落盘，避免成为可长期追踪的设备标识
        self.peerId = UUID().uuidString
        self.deviceName = HandoffText.sanitizedName(deviceName)
        self.platform = platform
    }

    public nonisolated static var currentPlatform: String {
        #if os(macOS)
        return "macOS"
        #else
        return "iOS"
        #endif
    }

    // MARK: - 启停

    /// 开始广播、监听与发现；重复调用只更新回调，不会重建监听
    public func start(
        encryptKeyHexProvider: @escaping @MainActor () -> String,
        onRemoteRelease: @escaping @Sendable (_ fromName: String) async -> Void
    ) {
        keyProvider = encryptKeyHexProvider
        onRemoteReleaseRequested = onRemoteRelease
        guard !isRunning else { return }
        isLoopbackOnly = false
        isRunning = true
        openListenerIfNeeded()
        openBrowserIfNeeded()
    }

    /// 取消监听、发现与全部进行中的连接；等待中的 `requestPeersToRelease` 会立即返回
    public func stop() {
        isRunning = false
        restartTask?.cancel()
        restartTask = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        let sessions = inbound
        inbound.removeAll()
        sessions.forEach { $0.close() }
        let requests = outbound
        outbound.removeAll()
        requests.forEach { $0.finish(false) }
        peerEndpoints.removeAll()
        discoveredPeers.removeAll()
    }

    // MARK: - 请求对端让出

    /// 并发通知所有已发现的对端让出眼镜，返回确认让出的设备名。没有对端、没有密钥或超时都会安全返回，不会抛错
    public func requestPeersToRelease(timeoutSeconds: TimeInterval = 1.5) async -> [String] {
        let targets = discoveredPeers.compactMap { peer in
            peerEndpoints[peer.peerId].map { (name: peer.name, endpoint: $0) }
        }
        guard !targets.isEmpty else { return [] }
        // 同一轮共用一个 nonce：某个对端即使把收到的请求转发给其他对端，也会被当作重放拒绝
        guard let line = makeSignedReleaseLine() else {
            onLog?(L("接力：本机没有 16 字节 encrypt_key，无法通知其他设备让出", "Handoff: no 16-byte encrypt_key on this device; cannot ask others to release"))
            return []
        }
        return await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask { @MainActor in
                    (index, await self.send(line: line, to: target.endpoint, timeoutSeconds: timeoutSeconds))
                }
            }
            var released: [Int] = []
            for await (index, ok) in group where ok { released.append(index) }
            return released.sorted().map { targets[$0].name }
        }
    }

    private func currentKey() -> Data? {
        keyProvider.flatMap { HandoffAuth.rawKey(fromHex: $0()) }
    }

    private func makeSignedReleaseLine() -> Data? {
        guard let key = currentKey() else { return nil }
        return try? HandoffRequest.signedRelease(key: key, fromPeerId: peerId, fromName: deviceName, ts: now()).encodedLine()
    }

    private func send(line: Data, to endpoint: NWEndpoint, timeoutSeconds: TimeInterval) async -> Bool {
        let request = OutboundRequest(connection: NWConnection(to: endpoint, using: Self.tcpParameters()))
        outbound.append(request)
        defer { outbound.removeAll { $0 === request } }
        return await withTaskCancellationHandler {
            await request.run(line: line, timeoutSeconds: timeoutSeconds)
        } onCancel: {
            Task { @MainActor in request.finish(false) }
        }
    }

    // MARK: - 监听与发现

    private static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.prohibitedInterfaceTypes = [.cellular]
        return params
    }

    private func openListenerIfNeeded() {
        guard isRunning, listener == nil else { return }
        let params = Self.tcpParameters()
        params.allowLocalEndpointReuse = true
        if isLoopbackOnly {
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }
        let created: NWListener
        do {
            created = try NWListener(using: params)
        } catch {
            onLog?(L("接力：无法开启局域网监听（\(error.localizedDescription)）", "Handoff: could not start LAN listener (\(error.localizedDescription))"))
            scheduleRestart()
            return
        }
        if !isLoopbackOnly {
            // 实例名用随机 peerId；TXT 只放 pid / name / plat，绝不放密钥、MAC 或眼镜信息
            created.service = NWListener.Service(
                name: peerId,
                type: Self.serviceType,
                txtRecord: NWTXTRecord(["pid": peerId, "name": deviceName, "plat": platform])
            )
        }
        created.stateUpdateHandler = { [weak self, weak created] state in
            MainActor.assumeIsolated {
                guard let self, let created, self.listener === created else { return }
                if case .failed(let error) = state {
                    // 典型场景：系统挂起后回收监听套接字
                    created.cancel()
                    self.listener = nil
                    self.onLog?(L("接力：局域网监听中断（\(error.localizedDescription)），稍后重建", "Handoff: LAN listener failed (\(error.localizedDescription)); restarting soon"))
                    self.scheduleRestart()
                }
            }
        }
        created.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        listener = created
        created.start(queue: .main)
    }

    private func openBrowserIfNeeded() {
        guard isRunning, !isLoopbackOnly, browser == nil else { return }
        let params = NWParameters()
        params.prohibitedInterfaceTypes = [.cellular]
        let created = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: params)
        created.stateUpdateHandler = { [weak self, weak created] state in
            MainActor.assumeIsolated {
                guard let self, let created, self.browser === created else { return }
                switch state {
                case .waiting(let error):
                    self.onLog?(L("接力：暂时无法发现局域网设备，请确认已允许本地网络权限（\(error.localizedDescription)）", "Handoff: LAN discovery unavailable; check the Local Network permission (\(error.localizedDescription))"))
                case .failed(let error):
                    created.cancel()
                    self.browser = nil
                    self.updatePeers([])
                    self.onLog?(L("接力：局域网发现中断（\(error.localizedDescription)），稍后重建", "Handoff: LAN discovery failed (\(error.localizedDescription)); restarting soon"))
                    self.scheduleRestart()
                default:
                    break
                }
            }
        }
        created.browseResultsChangedHandler = { [weak self, weak created] results, _ in
            MainActor.assumeIsolated {
                guard let self, let created, self.browser === created else { return }
                self.updatePeers(results.compactMap(Self.parse))
            }
        }
        browser = created
        created.start(queue: .main)
    }

    private func scheduleRestart() {
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.restartDelaySeconds))
            guard let self, !Task.isCancelled, self.isRunning else { return }
            self.openListenerIfNeeded()
            self.openBrowserIfNeeded()
        }
    }

    private static func parse(_ result: NWBrowser.Result) -> (HandoffPeer, NWEndpoint)? {
        // TXT 可能晚于实例到达，届时会再次回调
        guard case .bonjour(let txt) = result.metadata, let pid = txt["pid"], !pid.isEmpty else { return nil }
        return (HandoffPeer(peerId: pid, name: HandoffText.sanitizedName(txt["name"]), platform: HandoffText.sanitizedName(txt["plat"])), result.endpoint)
    }

    /// 更新在线设备：排除自己，并按 peerId 去重
    func updatePeers(_ found: [(HandoffPeer, NWEndpoint)]) {
        var endpoints: [String: NWEndpoint] = [:]
        var peers: [HandoffPeer] = []
        for (peer, endpoint) in found where peer.peerId != peerId && endpoints[peer.peerId] == nil {
            endpoints[peer.peerId] = endpoint
            peers.append(peer)
        }
        peers.sort { ($0.name, $0.peerId) < ($1.name, $1.peerId) }
        peerEndpoints = endpoints
        if discoveredPeers != peers { discoveredPeers = peers }
    }

    // MARK: - 处理对端请求

    private func accept(_ connection: NWConnection) {
        // 达到上限时淘汰最早仍在等待数据的连接，避免空连接占满名额
        if inbound.count >= Self.maxInboundSessions {
            guard let idle = inbound.firstIndex(where: { !$0.isProcessing }) else {
                connection.cancel()
                return
            }
            inbound.remove(at: idle).close()
        }
        let session = InboundSession(connection: connection)
        inbound.append(session)
        session.start(
            readTimeoutSeconds: Self.inboundReadTimeoutSeconds,
            onLine: { [weak self] session, line in self?.handle(line: line, from: session) },
            onClosed: { [weak self] session in self?.inbound.removeAll { $0 === session } }
        )
    }

    private func handle(line: Data, from session: InboundSession) {
        guard let request = try? JSONDecoder().decode(HandoffRequest.self, from: line) else {
            reject(session, reason: .malformed)
            return
        }
        if let rejection = auth.verify(request, key: currentKey(), selfPeerId: peerId, now: now()) {
            reject(session, reason: rejection)
            return
        }
        guard let onRemoteReleaseRequested else {
            reject(session, reason: .missingKey)
            return
        }
        let name = HandoffText.sanitizedName(request.fromName)
        Task { @MainActor [weak self] in
            await onRemoteReleaseRequested(name)
            guard let self else { return }
            session.reply(HandoffResponse(ok: true, peerId: self.peerId, name: self.deviceName).encodedLine())
        }
    }

    private func reject(_ session: InboundSession, reason: HandoffAuth.Rejection) {
        onLog?(L("接力：已拒绝一个未通过校验的让出请求（\(reason)）", "Handoff: rejected an unauthorized release request (\(reason))"))
        session.reply(HandoffResponse(ok: false, error: "unauthorized").encodedLine())
    }

    // MARK: - 单元测试入口（真实 TCP，不经 mDNS）

    /// 仅绑定 127.0.0.1 随机端口，返回实际端口
    func startLoopbackForTesting(
        encryptKeyHexProvider: @escaping @MainActor () -> String,
        onRemoteRelease: @escaping @Sendable (_ fromName: String) async -> Void
    ) async -> NWEndpoint.Port? {
        keyProvider = encryptKeyHexProvider
        onRemoteReleaseRequested = onRemoteRelease
        isLoopbackOnly = true
        isRunning = true
        openListenerIfNeeded()
        for _ in 0..<300 {
            if let listener, listener.state == .ready, let port = listener.port, port.rawValue != 0 { return port }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// 直连指定端点发送一次签名 release 请求
    func requestRelease(to endpoint: NWEndpoint, timeoutSeconds: TimeInterval = 1.5) async -> Bool {
        guard let line = makeSignedReleaseLine() else { return false }
        return await send(line: line, to: endpoint, timeoutSeconds: timeoutSeconds)
    }
}

/// 一次对端连入：读取一行 → 回复一行 → 关闭
@MainActor
private final class InboundSession {
    private(set) var isProcessing = false
    private let connection: NWConnection
    private var buffer = Data()
    private var isClosed = false
    private var readTimeout: DispatchWorkItem?
    private var onLine: ((InboundSession, Data) -> Void)?
    private var onClosed: ((InboundSession) -> Void)?

    init(connection: NWConnection) {
        self.connection = connection
    }

    func start(
        readTimeoutSeconds: TimeInterval,
        onLine: @escaping (InboundSession, Data) -> Void,
        onClosed: @escaping (InboundSession) -> Void
    ) {
        self.onLine = onLine
        self.onClosed = onClosed
        let timeout = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.close() }
        }
        readTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + readTimeoutSeconds, execute: timeout)
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .failed = state { self?.close() }
            }
        }
        connection.start(queue: .main)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: DeviceHandoffCoordinator.maxLineBytes) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                if let data { self.buffer.append(data) }
                if let newline = self.buffer.firstIndex(of: 0x0A), newline <= DeviceHandoffCoordinator.maxLineBytes {
                    self.isProcessing = true
                    self.readTimeout?.cancel()
                    self.onLine?(self, Data(self.buffer[..<newline]))
                } else if isComplete || error != nil || self.buffer.count > DeviceHandoffCoordinator.maxLineBytes {
                    self.close()
                } else {
                    self.receive()
                }
            }
        }
    }

    func reply(_ line: Data) {
        guard !isClosed else { return }
        connection.send(content: line, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        readTimeout?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        let callback = onClosed
        onLine = nil
        onClosed = nil
        callback?(self)
    }
}

/// 一次对外请求：发送一行 → 等一行回复；成功、失败、超时、取消只结算一次
@MainActor
private final class OutboundRequest {
    private let connection: NWConnection
    private var buffer = Data()
    private var isFinished = false
    private var timeout: DispatchWorkItem?
    private var continuation: CheckedContinuation<Bool, Never>?

    init(connection: NWConnection) {
        self.connection = connection
    }

    func run(line: Data, timeoutSeconds: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            guard !isFinished else {
                continuation.resume(returning: false)
                return
            }
            self.continuation = continuation
            let timeout = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.finish(false) }
            }
            self.timeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, timeoutSeconds), execute: timeout)
            connection.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    switch state {
                    case .waiting, .failed: self?.finish(false) // 对端不可达，无需等满超时
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
            connection.send(content: line, completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    if error != nil { self?.finish(false) }
                }
            })
            receive()
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: DeviceHandoffCoordinator.maxLineBytes) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !self.isFinished else { return }
                if let data { self.buffer.append(data) }
                if let newline = self.buffer.firstIndex(of: 0x0A) {
                    let response = try? JSONDecoder().decode(HandoffResponse.self, from: Data(self.buffer[..<newline]))
                    self.finish(response?.ok == true)
                } else if isComplete || error != nil || self.buffer.count > DeviceHandoffCoordinator.maxLineBytes {
                    self.finish(false)
                } else {
                    self.receive()
                }
            }
        }
    }

    func finish(_ ok: Bool) {
        guard !isFinished else { return }
        isFinished = true
        timeout?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation?.resume(returning: ok)
        continuation = nil
    }
}

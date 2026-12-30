import Foundation

/// 单次已鉴权会话（对齐 Android xiaolink WearSession.kt），所有状态操作串行在独立队列上
public final class WearSession: @unchecked Sendable {
    public enum State: String, Sendable {
        case negotiating = "Negotiating"
        case unauthenticated = "Unauthenticated"
        case authenticating = "Authenticating"
        case ready = "Ready"
        case failed = "Failed"
        case closed = "Closed"

        public var localizedTitle: String {
            switch self {
            case .negotiating: return L("协议协商中", "Negotiating")
            case .unauthenticated: return L("未鉴权（绑定模式）", "Unauthenticated (Bind)")
            case .authenticating: return L("安全鉴权中", "Authenticating")
            case .ready: return L("已连接", "Connected")
            case .failed: return L("连接失败", "Failed")
            case .closed: return L("已断开", "Disconnected")
            }
        }

        public var zhTitle: String { localizedTitle }
    }

    public struct Callbacks {
        public var onState: (State, String) -> Void
        public var onLog: (String) -> Void
        public var onPacket: (Data) -> Void
        public var onMass: (Data) -> Void
        public var onVoice: (Data) -> Void
        public var onPlain: (Data) -> Void

        public init(
            onState: @escaping (State, String) -> Void = { _, _ in },
            onLog: @escaping (String) -> Void = { _ in },
            onPacket: @escaping (Data) -> Void = { _ in },
            onMass: @escaping (Data) -> Void = { _ in },
            onVoice: @escaping (Data) -> Void = { _ in },
            onPlain: @escaping (Data) -> Void = { _ in }
        ) {
            self.onState = onState
            self.onLog = onLog
            self.onPacket = onPacket
            self.onMass = onMass
            self.onVoice = onVoice
            self.onPlain = onPlain
        }
    }

    private let queue = DispatchQueue(label: "com.miglassmod.wear-session")
    private let auth: WearAuth?
    private let write: (Data) -> Void
    private let callbacks: Callbacks

    private var keys: WearCrypto.Keys?
    private var authStep = 0
    private var hasStarted = false
    private var state: State = .negotiating
    private var retryTimer: DispatchSourceTimer?
    private var timeoutWork: DispatchWorkItem?
    private var transport: WearTransport!

    public init(
        token: Data?,
        phoneModel: String = "Mac",
        sdkInt: Int = 34,
        deviceType: Int = 0,
        appCapability: UInt64? = nil,
        mtu: Int = 16394,
        skipV1Probe: Bool = false,
        write: @escaping (Data) -> Void,
        callbacks: Callbacks
    ) {
        self.auth = token.map {
            WearAuth(
                token: $0,
                phoneModel: phoneModel,
                sdkInt: sdkInt,
                deviceType: deviceType,
                appCapability: appCapability
            )
        }
        self.write = write
        self.callbacks = callbacks
        self.transport = WearTransport(
            mtu: mtu,
            skipV1Probe: skipV1Probe,
            send: { [weak self] frame in self?.write(frame) },
            onMessage: { [weak self] ch, enc, payload in self?.onMessage(channel: ch, encrypted: enc, payload: payload) },
            onReady: { [weak self] ver in self?.onTransportReady(version: ver) }
        )
    }

    deinit {
        retryTimer?.cancel()
        timeoutWork?.cancel()
        keys?.clear()
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.hasStarted, self.state != .closed, self.state != .failed else { return }
            self.hasStarted = true
            self.setState(.negotiating, L("等待眼镜响应协议版本…", "Waiting for protocol version from glasses…"))
            do {
                try self.transport.start()
            } catch {
                self.fail(L("启动协议失败：\(error.localizedDescription)", "Failed to start transport: \(error.localizedDescription)"))
                return
            }
            self.scheduleRetry(intervalSeconds: 3)
            let timeout = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.state != .ready && self.state != .unauthenticated {
                    self.fail(L("握手超时（30s）", "Handshake timed out (30s)"))
                }
            }
            self.timeoutWork = timeout
            self.queue.asyncAfter(deadline: .now() + 30, execute: timeout)
        }
    }

    public func receive(_ bytes: Data) {
        queue.async { [weak self] in
            guard let self, self.state != .closed && self.state != .failed else { return }
            do {
                try self.transport.receive(bytes)
            } catch {
                self.fail(L("传输层错误：\(error.localizedDescription)", "Transport error: \(error.localizedDescription)"))
            }
        }
    }

    public func send(_ packet: Data, completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            defer { completion?() }
            guard self.state == .ready, let k = self.keys else {
                self.callbacks.onLog(L("会话未就绪，已丢弃指令", "Session not ready; dropped command"))
                return
            }
            do {
                self.callbacks.onLog("→ \(Self.describe(packet))")
                let encrypted = try WearCrypto.ctr(key: k.appKey, data: packet)
                try self.transport.sendMessage(encrypted, encrypted: true)
            } catch {
                self.callbacks.onLog(L("发送失败：\(error.localizedDescription)", "Send failed: \(error.localizedDescription)"))
            }
        }
    }

    public func sendPlain(_ packet: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.state == .unauthenticated else {
                self.callbacks.onLog(L("非绑定模式，丢弃明文包", "Not in bind mode; dropped plaintext packet"))
                return
            }
            do {
                self.callbacks.onLog("→ plain \(Self.describe(packet))")
                try self.transport.sendMessage(packet, encrypted: false)
            } catch {
                self.callbacks.onLog(L("明文发送失败：\(error.localizedDescription)", "Plaintext send failed: \(error.localizedDescription)"))
            }
        }
    }

    /// 强捕获 self 确保即使调用方紧接着将 session 置 nil，定时器取消与密钥擦除也必定执行
    public func close() {
        queue.async {
            self.cancelTimers()
            self.keys?.clear()
            self.keys = nil
            // 若已是 .failed，保留失败原因不再覆盖为 .closed
            if self.state != .closed && self.state != .failed {
                self.setState(.closed, L("已关闭", "Closed"))
            }
        }
    }

    private func onTransportReady(version: String) {
        callbacks.onLog(L("SPP 协议版本 \(version)", "Protocol version \(version)"))
        guard transport.isV2 else {
            fail(L("暂不支持 SPP v1 协议（\(version)）", "SPP v1 protocol not supported (\(version))"))
            return
        }
        guard let auth else {
            timeoutWork?.cancel()
            timeoutWork = nil
            setState(.unauthenticated, L("协议 \(version)（绑定模式）", "Protocol \(version) (bind mode)"))
            return
        }
        setState(.authenticating, L("协议 \(version)，正在发送 AppVerify", "Protocol \(version), sending AppVerify"))
        authStep = 1
        do {
            try transport.sendMessage(auth.appVerify(), encrypted: false)
        } catch {
            fail(L("发送 AppVerify 失败：\(error.localizedDescription)", "Failed to send AppVerify: \(error.localizedDescription)"))
        }
    }

    private func onMessage(channel: Int, encrypted: Bool, payload: Data) {
        if channel == 2 {
            guard let k = keys else {
                callbacks.onLog("Mass data before auth ignored")
                return
            }
            if encrypted {
                guard let plain = try? WearCrypto.ctr(key: k.deviceKey, data: payload) else {
                    callbacks.onLog("Mass channel decrypt failed; dropped")
                    return
                }
                callbacks.onMass(plain)
            } else {
                callbacks.onMass(payload)
            }
            return
        }
        if channel == 3 {
            guard let k = keys else {
                callbacks.onLog("Voice data before auth ignored")
                return
            }
            if encrypted {
                guard let plain = try? WearCrypto.ctr(key: k.deviceKey, data: payload) else {
                    callbacks.onLog("Voice channel decrypt failed; dropped")
                    return
                }
                callbacks.onVoice(plain)
            } else {
                callbacks.onVoice(payload)
            }
            return
        }
        guard channel == 1 else {
            callbacks.onLog(L("忽略通道 \(channel)（\(payload.count) B）", "Ignored channel \(channel) (\(payload.count) B)"))
            return
        }
        do {
            if !encrypted {
                try onAuthMessage(payload)
                return
            }
            guard let k = keys else {
                callbacks.onLog(L("鉴权前收到加密数据，忽略", "Ignored encrypted data before auth"))
                return
            }
            let plain = try WearCrypto.ctr(key: k.deviceKey, data: payload)
            callbacks.onLog("← \(Self.describe(plain))")
            callbacks.onPacket(plain)
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func onAuthMessage(_ payload: Data) throws {
        if state == .unauthenticated {
            callbacks.onLog("← plain \(Self.describe(payload))")
            callbacks.onPlain(payload)
            return
        }
        guard let auth else {
            callbacks.onLog("Plain packet: \(Self.describe(payload))")
            return
        }
        switch authStep {
        case 1:
            let confirm = try auth.onDeviceVerify(payload)
            authStep = 2
            callbacks.onLog(L("设备签名校验通过，发送 AppConfirm", "Device signature verified, sending AppConfirm"))
            try transport.sendMessage(confirm, encrypted: false)
        case 2:
            let caps = try auth.onDeviceConfirm(payload)
            keys = auth.keys
            authStep = 3
            timeoutWork?.cancel()
            timeoutWork = nil
            scheduleRetry(intervalSeconds: 10)
            setState(.ready, L("鉴权成功（\(caps)）", "Authenticated (\(caps))"))
        default:
            callbacks.onLog("Plain packet: \(Self.describe(payload))")
        }
    }

    private func scheduleRetry(intervalSeconds: Int) {
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(intervalSeconds), repeating: .seconds(intervalSeconds))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.transport.retryPending() {
                self.fail(WearTransport.Error.maxRetriesExceeded.localizedDescription)
            }
        }
        timer.resume()
        retryTimer = timer
    }

    private func cancelTimers() {
        retryTimer?.cancel()
        retryTimer = nil
        timeoutWork?.cancel()
        timeoutWork = nil
    }

    private func setState(_ newState: State, _ detail: String) {
        state = newState
        callbacks.onState(newState, detail)
        callbacks.onLog("[\(newState.rawValue)] \(detail)")
    }

    private func fail(_ reason: String) {
        guard state != .failed && state != .closed else { return }
        cancelTimers()
        setState(.failed, reason)
    }

    public static func describe(_ packet: Data) -> String {
        guard let fields = try? Proto.decode(packet) else {
            return "\(packet.count) B: \(Proto.hex(packet.prefix(32)))"
        }
        let type = Proto.scalar(fields, 1).map(String.init) ?? "?"
        let id = Proto.scalar(fields, 2).map(String.init) ?? "?"
        let err = Proto.scalar(fields, 100).flatMap { $0 != 0 ? " err=\($0)" : nil } ?? ""
        return "type=\(type) id=\(id)\(err) (\(packet.count) B)"
    }
}

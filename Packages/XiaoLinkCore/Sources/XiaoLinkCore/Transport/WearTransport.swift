import Foundation

/// WearTransport（对齐 Android xiaolink WearTransport.kt）：SPP 版本探测 + V2 L1 (0xA5A5, CRC16, ACK/NAK, MPS)
public final class WearTransport {
    public enum Error: Swift.Error, LocalizedError {
        case invalidState(String)
        case messageTooLarge
        case sendWindowFull
        case bufferLimitExceeded
        case invalidFrame(String)
        case crcMismatch
        case unknownPacketType(Int)
        case maxRetriesExceeded

        public var errorDescription: String? {
            switch self {
            case .invalidState(let msg): return L("传输层状态错误：\(msg)", "Transport state error: \(msg)")
            case .messageTooLarge: return L("消息超过协商的 MPS 限制", "Message exceeds negotiated MPS limit")
            case .sendWindowFull: return L("发送窗口已满", "Send window full")
            case .bufferLimitExceeded: return L("接收缓冲区超限", "Receive buffer limit exceeded")
            case .invalidFrame(let msg): return L("协议帧格式错误：\(msg)", "Invalid protocol frame: \(msg)")
            case .crcMismatch: return L("L1 CRC16 校验失败", "L1 CRC16 mismatch")
            case .unknownPacketType(let t): return L("未知的 L1 包类型 \(t)", "Unknown L1 packet type \(t)")
            case .maxRetriesExceeded: return L("指令多次重传无应答，连接可能已中断", "Frame retry limit exceeded; peer unresponsive")
            }
        }
    }

    private struct PendingFrame {
        let data: Data
        var retries: Int = 0
    }

    private static let maxPendingRetries = 5
    private static let compactThreshold = 65_536

    private let send: (Data) -> Void
    private let onMessage: (_ channel: Int, _ encrypted: Bool, _ payload: Data) -> Void
    private let onReady: (_ version: String) -> Void
    private let mtu: Int
    private let skipV1Probe: Bool

    public private(set) var version: String = ""
    public private(set) var ready: Bool = false

    public var isV2: Bool {
        guard let major = Int(version.split(separator: ".").first ?? "") else { return false }
        return (2...3).contains(major)
    }

    private var buffer: [UInt8] = []
    private var readOffset = 0
    private var serial = 0
    private var txSequence = 0
    private var rxSequence = 0
    private var remoteMps = 64512
    private var pendingOrder: [Int] = []
    private var pendingFrames: [Int: PendingFrame] = [:]
    private var startFrame: Data?

    private var availableBytes: Int { buffer.count - readOffset }

    public init(
        mtu: Int = 16394,
        skipV1Probe: Bool = false,
        send: @escaping (Data) -> Void,
        onMessage: @escaping (_ channel: Int, _ encrypted: Bool, _ payload: Data) -> Void,
        onReady: @escaping (_ version: String) -> Void
    ) {
        self.mtu = max(20, mtu)
        self.skipV1Probe = skipV1Probe
        self.send = send
        self.onMessage = onMessage
        self.onReady = onReady
    }

    public func start() throws {
        guard version.isEmpty else {
            throw Error.invalidState("Create a new WearTransport per connection")
        }
        if skipV1Probe {
            // BLE GATT (FE95 005F/005E) 直接走 V2 L1 Start Config，不走 SPP V1 版本探测帧
            version = "3.0.0"
            var startPayload = Data([1])
            startPayload.append(Self.startConfig())
            let frame = Self.l1Frame(type: 2, sequence: 0, payload: startPayload)
            startFrame = frame
            emit(frame)
            return
        }
        let seq = serial
        serial += 1
        let probe = Self.v1Frame(channel: 0, opcode: 0, sequence: seq, dataType: 0, payload: Data(), needResponse: true)
        startFrame = probe
        emit(probe)
    }

    public func sendMessage(_ payload: Data, encrypted: Bool) throws {
        guard ready else { throw Error.invalidState("Negotiation not ready") }
        if isV2 {
            guard payload.count + 2 <= remoteMps else { throw Error.messageTooLarge }
            guard pendingFrames.count < 32 else { throw Error.sendWindowFull }
            let seq = txSequence
            txSequence = (txSequence + 1) & 0xFF
            var l2 = Data([1, encrypted ? 2 : 1])
            l2.append(payload)
            let frame = Self.l1Frame(type: 3, sequence: seq, payload: l2)
            if pendingFrames[seq] == nil {
                pendingOrder.append(seq)
            }
            pendingFrames[seq] = PendingFrame(data: frame, retries: 0)
            emit(frame)
        } else {
            let seq = serial & 0xFF
            serial += 1
            send(Self.v1Frame(channel: 2, opcode: 2, sequence: seq, dataType: encrypted ? 1 : 2, payload: payload))
        }
    }

    /// 重传尚未收到 ACK 的帧；返回 false 表示有帧超过最大重传次数（上层应判定断链）
    @discardableResult
    public func retryPending() -> Bool {
        if !ready {
            if let frame = startFrame { emit(frame) }
            return true
        }
        for seq in pendingOrder {
            guard var entry = pendingFrames[seq] else { continue }
            entry.retries += 1
            if entry.retries > Self.maxPendingRetries {
                return false
            }
            pendingFrames[seq] = entry
            emit(entry.data)
        }
        return true
    }

    public func receive(_ bytes: Data) throws {
        guard availableBytes + bytes.count <= 262_144 else {
            throw Error.bufferLimitExceeded
        }
        buffer.append(contentsOf: bytes)
        while true {
            if version.isEmpty || !isV2 {
                if !(try readV1()) { return }
            } else {
                if !(try readV2()) { return }
            }
        }
    }

    private func consume(_ count: Int) {
        readOffset += count
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= Self.compactThreshold {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }

    private func readV1() throws -> Bool {
        // 线性扫描同步到 0xBA 0xDC 0xFE 帧头（避免 O(n²) 逐字节移位）
        if availableBytes >= 3 && (buffer[readOffset] != 0xBA || buffer[readOffset + 1] != 0xDC || buffer[readOffset + 2] != 0xFE) {
            var scan = readOffset + 1
            let limit = buffer.count - 2
            while scan < limit {
                if buffer[scan] == 0xBA && buffer[scan + 1] == 0xDC && buffer[scan + 2] == 0xFE {
                    break
                }
                scan += 1
            }
            consume(scan - readOffset)
        }
        guard availableBytes >= 7 else { return false }
        guard buffer[readOffset] == 0xBA && buffer[readOffset + 1] == 0xDC && buffer[readOffset + 2] == 0xFE else {
            return false
        }

        let length = Self.u16(buffer, readOffset + 5)
        guard length >= 3 else { throw Error.invalidFrame("Invalid SPP frame length") }
        let total = length + 8
        guard availableBytes >= total else { return false }

        let start = readOffset
        let end = start + total
        guard buffer[end - 1] == 0xEF else {
            consume(total)
            throw Error.invalidFrame("Invalid SPP frame terminator")
        }
        let header = Self.u16(buffer, start + 3)
        guard (header & 0x3FF0) == 0 else {
            consume(total)
            throw Error.invalidFrame("Invalid SPP header")
        }
        let channel = header & 15
        let dataType = buffer[start + 9]
        let payload = Data(buffer[(start + 10)..<(end - 1)])
        consume(total)

        if version.isEmpty {
            guard channel == 0, !payload.isEmpty else { return true }
            version = payload.map { String($0) }.joined(separator: ".")
            if isV2 {
                var startPayload = Data([1])
                startPayload.append(Self.startConfig())
                let frame = Self.l1Frame(type: 2, sequence: 0, payload: startPayload)
                startFrame = frame
                emit(frame)
            } else {
                startFrame = nil
                ready = true
                onReady(version)
            }
        } else {
            if (header & 0x8000) != 0 && !payload.isEmpty {
                let mappedChannel = (channel == 1 || channel == 2) ? 1 : channel
                onMessage(mappedChannel, dataType == 1, payload)
            }
        }
        return true
    }

    private func readV2() throws -> Bool {
        // 线性扫描同步到 0xA5 0xA5 帧头
        if availableBytes >= 2 && (buffer[readOffset] != 0xA5 || buffer[readOffset + 1] != 0xA5) {
            var scan = readOffset + 1
            let limit = buffer.count - 1
            while scan < limit {
                if buffer[scan] == 0xA5 && buffer[scan + 1] == 0xA5 {
                    break
                }
                scan += 1
            }
            consume(scan - readOffset)
        }
        guard availableBytes >= 8 else { return false }
        guard buffer[readOffset] == 0xA5 && buffer[readOffset + 1] == 0xA5 else { return false }

        let start = readOffset
        let length = Self.u16(buffer, start + 4)
        let total = 8 + length
        guard availableBytes >= total else { return false }

        let typeByte = buffer[start + 2]
        let seq = Int(buffer[start + 3])
        let expectedCrc = Self.u16(buffer, start + 6)
        let payload = Data(buffer[(start + 8)..<(start + total)])
        consume(total)

        guard Self.crc16(payload) == expectedCrc else { throw Error.crcMismatch }

        let type = Int(typeByte & 15)
        let force = (typeByte & 16) != 0

        switch type {
        case 0: // NAK
            acknowledge((seq - 1) & 0xFF)
            for key in pendingOrder {
                if let pending = pendingFrames[key] { emit(pending.data) }
            }
        case 1: // ACK
            acknowledge(seq)
        case 2: // L1 Config
            guard !payload.isEmpty else { throw Error.invalidFrame("Empty L1 command") }
            switch payload[payload.startIndex] {
            case 1:
                try readConfig(payload)
                var reply = Data([2])
                reply.append(Self.startConfig())
                emit(Self.l1Frame(type: 2, sequence: 0, payload: reply))
            case 2:
                try readConfig(payload)
                if !ready {
                    ready = true
                    startFrame = nil
                    onReady(version)
                }
            default:
                break
            }
        case 3: // Data
            guard payload.count >= 2 else { throw Error.invalidFrame("Missing L2 header") }
            guard ready else { throw Error.invalidState("Data before L1 negotiation") }
            let pBytes = [UInt8](payload)
            let channel = Int(pBytes[0])
            if force {
                rxSequence = (seq + 1) & 0xFF
            } else if channel != 7 {
                if seq != rxSequence {
                    if ((seq - rxSequence) & 0xFF) < 128 {
                        emit(Self.l1Frame(type: 0, sequence: rxSequence, payload: Data()))
                    } else {
                        emit(Self.l1Frame(type: 1, sequence: (rxSequence - 1) & 0xFF, payload: Data()))
                    }
                    return true
                }
                emit(Self.l1Frame(type: 1, sequence: seq, payload: Data()))
                rxSequence = (rxSequence + 1) & 0xFF
            }
            onMessage(channel, pBytes[1] == 2, Data(pBytes[2...]))
        default:
            throw Error.unknownPacketType(type)
        }
        return true
    }

    private func acknowledge(_ seq: Int) {
        guard let idx = pendingOrder.firstIndex(of: seq) else { return }
        for i in 0...idx {
            pendingFrames.removeValue(forKey: pendingOrder[i])
        }
        pendingOrder.removeFirst(idx + 1)
    }

    private func readConfig(_ payload: Data) throws {
        let b = [UInt8](payload)
        var offset = 1
        while offset < b.count {
            guard offset + 3 <= b.count else { throw Error.invalidFrame("Truncated L1 configuration") }
            let type = Int(b[offset])
            let length = Self.u16(b, offset + 1)
            offset += 3
            guard offset + length <= b.count else { throw Error.invalidFrame("Truncated L1 config value") }
            if type == 1, length > 0 {
                // 解析眼镜回报的真实协议版本号（如 03 01 41 -> 3.1.65）
                version = b[offset..<(offset + length)].map { String($0) }.joined(separator: ".")
            } else if type == 2 {
                guard length == 2 else { throw Error.invalidFrame("Invalid MPS length") }
                let mps = Self.u16(b, offset)
                guard (2...64512).contains(mps) else { throw Error.invalidFrame("Unsupported MPS \(mps)") }
                remoteMps = mps
            }
            offset += length
        }
    }

    private func emit(_ frame: Data) {
        var offset = 0
        while offset < frame.count {
            let end = min(frame.count, offset + mtu)
            let startIdx = frame.index(frame.startIndex, offsetBy: offset)
            let endIdx = frame.index(frame.startIndex, offsetBy: end)
            send(Data(frame[startIdx..<endIdx]))
            offset = end
        }
    }

    public static func crc16(_ bytes: Data) -> Int {
        var crc = 0
        for byte in bytes {
            crc ^= Int(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
        }
        return crc & 0xFFFF
    }

    public static func l1Frame(type: Int, sequence: Int, payload: Data) -> Data {
        precondition(payload.count <= 65535)
        let crc = crc16(payload)
        var out = Data(capacity: 8 + payload.count)
        out.append(0xA5)
        out.append(0xA5)
        out.append(UInt8(type & 0xFF))
        out.append(UInt8(sequence & 0xFF))
        out.append(UInt8(payload.count & 0xFF))
        out.append(UInt8((payload.count >> 8) & 0xFF))
        out.append(UInt8(crc & 0xFF))
        out.append(UInt8((crc >> 8) & 0xFF))
        out.append(payload)
        return out
    }

    public static func v1Frame(
        channel: Int,
        opcode: Int,
        sequence: Int,
        dataType: Int,
        payload: Data,
        needResponse: Bool = false
    ) -> Data {
        precondition(payload.count <= 65532)
        let length = payload.count + 3
        var out = Data(capacity: 11 + payload.count)
        out.append(contentsOf: [
            0xBA, 0xDC, 0xFE,
            UInt8(channel & 0xFF),
            needResponse ? 0xC0 : 0x80,
            UInt8(length & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8(opcode & 0xFF),
            UInt8(sequence & 0xFF),
            UInt8(dataType & 0xFF),
        ])
        out.append(payload)
        out.append(0xEF)
        return out
    }

    public static func v2StartFrame() -> Data {
        var startPayload = Data([1])
        startPayload.append(startConfig())
        return l1Frame(type: 2, sequence: 0, payload: startPayload)
    }

    private static func startConfig() -> Data {
        Data([1, 3, 0, 1, 0, 0, 2, 2, 0, 0, 0xFC, 3, 2, 0, 32, 0, 4, 2, 0, 0x10, 0x27])
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }
}

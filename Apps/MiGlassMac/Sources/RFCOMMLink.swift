import CoreBluetooth
import Foundation
import IOBluetooth
import XiaoLinkCore

public struct MacPairedDevice: Identifiable, Hashable, Sendable {
    public let name: String
    public let address: String
    public let isConnected: Bool
    /// 是否具备已连接的经典蓝牙 SPP (0x1101) 通道（排除仅 BLE 绑定的 `connected=false, services=0` 设备）
    public let isClassicSPPReady: Bool
    public var id: String { address }

    /// 精确识别小米 AI 眼镜（避免把小米耳机、音箱误标为眼镜）
    public var isLikelyGlasses: Bool {
        let lower = name.lowercased()
        if lower.contains("glass") || lower.contains("眼镜") || lower.contains("o95") || lower.contains("662d") {
            return true
        }
        return false
    }
}

public enum MacBluetoothPermission {
    public static var isDenied: Bool {
        let auth = CBManager.authorization
        return auth == .denied || auth == .restricted
    }
}

/// macOS 经典蓝牙 RFCOMM SPP 链路实现（全量 IOBluetooth 调用统一在主线程异步执行，无阻塞锁与通道泄漏）
public final class RFCOMMLink: NSObject, BluetoothLink, @unchecked Sendable {
    public enum Error: Swift.Error, LocalizedError {
        case deviceNotFound(String)
        case sdpQueryFailed(IOReturn)
        case sdpTimeout
        case sppChannelNotFound
        case openChannelFailed(IOReturn)
        case openTimeout
        case cancelled
        case channelClosed
        case writeFailed(IOReturn)

        public var errorDescription: String? {
            switch self {
            case .deviceNotFound(let addr):
                return L(
                    "未在系统已配对蓝牙中找到设备 \(addr)，请先在「系统设置 → 蓝牙」中配对眼镜",
                    "Paired Bluetooth device \(addr) not found. Please pair your glasses in System Settings → Bluetooth first"
                )
            case .sdpQueryFailed(let code):
                return L(
                    "蓝牙 SDP 服务查询失败（\(code)），请确认眼镜已开机且在附近",
                    "Bluetooth SDP query failed (\(code)). Make sure glasses are powered on and nearby"
                )
            case .sdpTimeout:
                return L("蓝牙 SDP 服务查询超时（10s）", "Bluetooth SDP query timed out (10s)")
            case .sppChannelNotFound:
                return L("未在眼镜上发现 SPP (0x1101) RFCOMM 服务通道", "SPP (0x1101) RFCOMM channel not found on device")
            case .openChannelFailed(let code):
                return L("打开蓝牙 RFCOMM 通道失败（\(code)）", "Failed to open RFCOMM channel (\(code))")
            case .openTimeout:
                return L("打开蓝牙 RFCOMM 通道超时（15s）", "Opening RFCOMM channel timed out (15s)")
            case .cancelled:
                return L("连接已取消", "Connection cancelled")
            case .channelClosed:
                return L("RFCOMM 通道已关闭", "RFCOMM channel is closed")
            case .writeFailed(let code):
                return L("RFCOMM 写入失败（\(code)）", "RFCOMM write failed (\(code))")
            }
        }
    }

    public let displayName: String
    public let address: String
    public var transportKind: BluetoothTransportKind { .classicSPP }
    public var maxWriteChunkSize: Int { 16394 }

    private let deviceAddress: String

    // 以下全部状态严格在主线程（MainActor）读写，避免 IOBluetooth 线程与锁竞争
    private var device: IOBluetoothDevice?
    private var channel: IOBluetoothRFCOMMChannel?
    private var wasAlreadyConnected = false
    private var onBytes: (@Sendable (Data) -> Void)?
    private var onClosed: (@Sendable (Swift.Error?) -> Void)?
    private var isClosed = false

    // 异步 SDP / Open 续体与超时任务
    private var sdpContinuation: CheckedContinuation<Void, Swift.Error>?
    private var sdpTimeoutWork: DispatchWorkItem?
    private var openContinuation: CheckedContinuation<IOBluetoothRFCOMMChannel, Swift.Error>?
    private var openTimeoutWork: DispatchWorkItem?

    // 非阻塞异步发送 FIFO 队列
    private var writeQueue: [Data] = []
    private var writeInFlight = false

    public init(name: String, address: String) {
        self.displayName = name
        self.address = address.uppercased()
        self.deviceAddress = address.uppercased().replacingOccurrences(of: ":", with: "-")
        super.init()
    }

    @MainActor
    public static func pairedDevices() -> [MacPairedDevice] {
        guard let list = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return [] }
        let sppUuid = IOBluetoothSDPUUID(uuid16: BluetoothSDPUUID16(kBluetoothSDPUUID16ServiceClassSerialPort.rawValue))!
        var byAddress: [String: MacPairedDevice] = [:]
        for dev in list {
            guard let addr = dev.addressString?.replacingOccurrences(of: "-", with: ":").uppercased() else { continue }
            let name = dev.name ?? addr
            let connected = dev.isConnected()
            var chId: BluetoothRFCOMMChannelID = 0
            let hasSpp = connected
                && dev.getServiceRecord(for: sppUuid)?.getRFCOMMChannelID(&chId) == kIOReturnSuccess
                && chId != 0
            let candidate = MacPairedDevice(name: name, address: addr, isConnected: connected, isClassicSPPReady: hasSpp)
            if let existing = byAddress[addr] {
                // 去重同 MAC 记录，优先保留已连接且具备 SPP 通道的条目
                if (candidate.isClassicSPPReady && !existing.isClassicSPPReady)
                    || (candidate.isConnected && !existing.isConnected) {
                    byAddress[addr] = candidate
                }
            } else {
                byAddress[addr] = candidate
            }
        }
        return byAddress.values.sorted { a, b in
            if a.isLikelyGlasses != b.isLikelyGlasses { return a.isLikelyGlasses }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private static func normalizeMAC(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
            .uppercased()
        let parts = cleaned.split(separator: ":")
        guard parts.count == 6,
              parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else {
            return nil
        }
        return cleaned
    }

    private static func isLikelyGlassesName(_ name: String) -> Bool {
        MacAudioRoute.isLikelyGlassesName(name)
    }

    /// 收集所有匹配眼镜的原始 IOBluetoothDevice 实例（保留同 MAC 的多条记录，且在 pairedDevices 缺失时按 MAC 直接回退查询）
    @MainActor
    private static func resolveMatchingBluetoothDevices(
        name: String?,
        address: String?,
        connectedOnly: Bool
    ) -> (devices: [IOBluetoothDevice], rawPairedCount: Int) {
        let rawList = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let normalizedTarget = normalizeMAC(address)

        var matched: [IOBluetoothDevice] = []
        var seenPointers = Set<ObjectIdentifier>()

        func appendIfNew(_ dev: IOBluetoothDevice) {
            if connectedOnly && !dev.isConnected() { return }
            let oid = ObjectIdentifier(dev)
            if seenPointers.insert(oid).inserted {
                matched.append(dev)
            }
        }

        // 1. 地址精确匹配（保留同 MAC 的全部底层实例，避免双模记录漏断其中之一）
        if let target = normalizedTarget {
            for dev in rawList {
                if normalizeMAC(dev.addressString) == target {
                    appendIfNew(dev)
                }
            }
        }

        // 2. 同名匹配
        if matched.isEmpty, let name, !name.isEmpty {
            for dev in rawList {
                if let devName = dev.name, devName.caseInsensitiveCompare(name) == .orderedSame {
                    appendIfNew(dev)
                }
            }
        }

        // 3. 全部疑似眼镜设备
        if matched.isEmpty {
            for dev in rawList {
                if let devName = dev.name, isLikelyGlassesName(devName) {
                    appendIfNew(dev)
                }
            }
        }

        // 4. 直接按已知 MAC 地址兜底（即使 pairedDevices() 列表未刷新或返回空也能直达系统蓝牙设备）
        if let target = normalizedTarget,
           let direct = IOBluetoothDevice(addressString: target.replacingOccurrences(of: ":", with: "-")) {
            appendIfNew(direct)
        }

        return (matched, rawList.count)
    }

    /// 唤起已配对眼镜的经典蓝牙链路（地址 → 同名 → 疑似眼镜），连上或超过 `seconds` 后返回。
    /// 返回 nil 表示系统里没有已配对的眼镜
    @MainActor
    public static func wakeClassicLink(name: String, address: String? = nil, seconds: Int = 8) async -> Bool? {
        stopYieldGuard()
        let resolved = resolveMatchingBluetoothDevices(name: name, address: address, connectedOnly: false)
        let devices = resolved.devices
        guard !devices.isEmpty else { return nil }
        classicConnectTarget.closesOnConnect = false
        if devices.contains(where: { $0.isConnected() }) { return true }

        // 传入 target 才是异步连接；不传会在主线程阻塞到寻呼超时
        for device in devices { _ = device.openConnection(classicConnectTarget) }
        for _ in 0..<(seconds * 4) {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
            if devices.contains(where: { $0.isConnected() }) { return true }
        }
        return false
    }

    // MARK: - 让出态经典蓝牙与音频守护

    @MainActor
    private static let yieldGuard = ClassicYieldGuard()

    /// 启动「已让出」状态守护：若眼镜经典蓝牙在让出后主动回连 Mac，或系统音频被切回眼镜，立即自动断开并切回本机音频。
    @MainActor
    public static func startYieldGuard(address: String? = nil, log: ((String) -> Void)? = nil) {
        classicConnectTarget.closesOnConnect = true
        yieldGuard.start(targetAddress: normalizeMAC(address), log: log)
    }

    /// 停止「已让出」状态守护（在用户主动从 Mac 接管眼镜或连接前调用）。
    @MainActor
    public static func stopYieldGuard() {
        yieldGuard.stop()
        classicConnectTarget.closesOnConnect = false
    }

    /// 断开已配对眼镜的系统级经典蓝牙基带，并切离 Mac 系统默认音频，让眼镜可以被另一台设备完整接管（含音频）。
    /// 只处理已配对的眼镜，不会误断耳机等设备。返回 true 表示已确认本机不再持有眼镜的经典链路与音频输出。
    @MainActor
    public static func releaseClassicLink(
        name: String? = nil,
        address: String? = nil,
        maxWaitSeconds: Double = 1.5,
        log: ((String) -> Void)? = nil
    ) async -> Bool {
        // 唤起请求可能仍在寻呼：让它迟到连上时立刻断开，避免让出之后又把眼镜抢回来
        classicConnectTarget.closesOnConnect = true

        // 1. 先把 Mac 默认音频输出/输入切离眼镜，立即停止声音从眼镜播，并释放 coreaudiod 对 A2DP/HFP 的引用
        for audioNote in MacAudioRoute.switchAwayFromGlassesIfNeeded() {
            log?(L("接力：\(audioNote)", "Handoff: \(audioNote)"))
        }

        // 2. 收集全部匹配的原始 IOBluetoothDevice 实例（先看已连接，若为空且有地址也尝试直查）
        var resolved = resolveMatchingBluetoothDevices(name: name, address: address, connectedOnly: true)
        if resolved.devices.isEmpty {
            let allMatched = resolveMatchingBluetoothDevices(name: name, address: address, connectedOnly: false)
            if !allMatched.devices.isEmpty {
                resolved = allMatched
            }
        }

        let devices = resolved.devices
        log?(L(
            "接力：系统蓝牙检索到 \(resolved.rawPairedCount) 台已配对设备，匹配眼镜实例 \(devices.count) 个",
            "Handoff: found \(resolved.rawPairedCount) paired Bluetooth device(s), \(devices.count) matching glasses instance(s)"
        ))

        if devices.isEmpty {
            // 若系统根本没返回任何可断开的经典蓝牙对象，但音频仍指向眼镜，说明未真正释放
            return !MacAudioRoute.isDefaultOutputOnGlasses()
        }

        for device in devices {
            let wasConnected = device.isConnected()
            let rc = device.closeConnection()
            let devName = device.name ?? device.addressString ?? "glasses"
            log?(L(
                "接力：断开经典蓝牙「\(devName)」(connected=\(wasConnected)) -> rc=\(rc)",
                "Handoff: closeConnection(\"\(devName)\", connected=\(wasConnected)) -> rc=\(rc)"
            ))
        }

        let deadline = ContinuousClock.now + .seconds(maxWaitSeconds)
        while devices.contains(where: { $0.isConnected() }) || MacAudioRoute.isDefaultOutputOnGlasses() {
            // 若音频路由在断开瞬间仍留在眼镜，再次尝试切离
            if MacAudioRoute.isDefaultOutputOnGlasses() {
                _ = MacAudioRoute.switchAwayFromGlassesIfNeeded()
            }
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        return true
    }

    /// 全程持有：回调可能晚于 wakeClassicLink 返回
    private static let classicConnectTarget = ClassicConnectTarget()

    public func open(
        onBytes: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (Swift.Error?) -> Void
    ) async throws {
        await MainActor.run {
            self.onBytes = onBytes
            self.onClosed = onClosed
            self.isClosed = false
            self.writeQueue.removeAll()
            self.writeInFlight = false
        }

        try await openOnMain()
    }

    @MainActor
    private func openOnMain() async throws {
        guard let dev = IOBluetoothDevice(addressString: deviceAddress) else {
            throw Error.deviceNotFound(address)
        }
        self.device = dev
        self.wasAlreadyConnected = dev.isConnected()

        let sppUuid = IOBluetoothSDPUUID(uuid16: BluetoothSDPUUID16(kBluetoothSDPUUID16ServiceClassSerialPort.rawValue))!

        // 1. 优先尝试缓存的 SPP 通道；若打开失败再强制执行一次完整异步 SDP 查询
        if let cachedChannelId = lookupSPPChannelID(on: dev, sppUuid: sppUuid) {
            do {
                let ch = try await openRFCOMMAsync(device: dev, channelID: cachedChannelId)
                if isClosed {
                    ch.setDelegate(nil)
                    ch.close()
                    throw Error.cancelled
                }
                self.channel = ch
                return
            } catch Error.cancelled {
                throw Error.cancelled
            } catch {
                // 缓存通道可能已失效，回退到重新执行异步 SDP 查询
            }
        }

        if isClosed { throw Error.cancelled }

        // 2. 异步 SDP 查询（优先按 SPP UUID 查询，查不到再全量查一次）
        try await performSDPQueryAsync(device: dev, uuids: [sppUuid])
        var channelId = lookupSPPChannelID(on: dev, sppUuid: sppUuid)
        if channelId == nil && !isClosed {
            try await performSDPQueryAsync(device: dev, uuids: nil)
            channelId = lookupSPPChannelID(on: dev, sppUuid: sppUuid)
        }
        if isClosed { throw Error.cancelled }
        guard let resolvedId = channelId else {
            throw Error.sppChannelNotFound
        }

        // 3. 异步打开 RFCOMM 通道
        let ch = try await openRFCOMMAsync(device: dev, channelID: resolvedId)
        if isClosed {
            ch.setDelegate(nil)
            ch.close()
            throw Error.cancelled
        }
        self.channel = ch
    }

    @MainActor
    private func lookupSPPChannelID(on dev: IOBluetoothDevice, sppUuid: IOBluetoothSDPUUID) -> BluetoothRFCOMMChannelID? {
        var channelId: BluetoothRFCOMMChannelID = 0
        if let record = dev.getServiceRecord(for: sppUuid),
           record.getRFCOMMChannelID(&channelId) == kIOReturnSuccess,
           channelId != 0 {
            return channelId
        }
        if let services = dev.services as? [IOBluetoothSDPServiceRecord] {
            for svc in services {
                var cid: BluetoothRFCOMMChannelID = 0
                if svc.getRFCOMMChannelID(&cid) == kIOReturnSuccess, cid != 0,
                   svc.hasService(from: [sppUuid as Any]) {
                    return cid
                }
            }
        }
        return nil
    }

    @MainActor
    private func performSDPQueryAsync(device dev: IOBluetoothDevice, uuids: [Any]?) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Swift.Error>) in
            if self.isClosed {
                cont.resume(throwing: Error.cancelled)
                return
            }
            self.sdpContinuation = cont
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.sdpContinuation else { return }
                self.sdpContinuation = nil
                self.sdpTimeoutWork = nil
                pending.resume(throwing: Error.sdpTimeout)
            }
            self.sdpTimeoutWork = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeout)

            let status: IOReturn
            if let uuids {
                status = dev.performSDPQuery(self, uuids: uuids)
            } else {
                status = dev.performSDPQuery(self)
            }
            if status != kIOReturnSuccess {
                timeout.cancel()
                self.sdpTimeoutWork = nil
                if let pending = self.sdpContinuation {
                    self.sdpContinuation = nil
                    pending.resume(throwing: Error.sdpQueryFailed(status))
                }
            }
        }
    }

    @MainActor
    private func openRFCOMMAsync(device dev: IOBluetoothDevice, channelID: BluetoothRFCOMMChannelID) async throws -> IOBluetoothRFCOMMChannel {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<IOBluetoothRFCOMMChannel, Swift.Error>) in
            if self.isClosed {
                cont.resume(throwing: Error.cancelled)
                return
            }
            self.openContinuation = cont
            var pendingChannel: IOBluetoothRFCOMMChannel?

            let timeout = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.openContinuation else { return }
                self.openContinuation = nil
                self.openTimeoutWork = nil
                pendingChannel?.setDelegate(nil)
                pendingChannel?.close()
                pending.resume(throwing: Error.openTimeout)
            }
            self.openTimeoutWork = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)

            let status = dev.openRFCOMMChannelAsync(&pendingChannel, withChannelID: channelID, delegate: self)
            if status != kIOReturnSuccess {
                timeout.cancel()
                self.openTimeoutWork = nil
                if let pending = self.openContinuation {
                    self.openContinuation = nil
                    pending.resume(throwing: Error.openChannelFailed(status))
                }
            } else if let ch = pendingChannel {
                // 保存引用以便在打开途中被 close() 取消时可以立即关闭通道
                self.channel = ch
            }
        }
    }

    public func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.enqueueWriteOnMain(data)
        }
    }

    @MainActor
    private func enqueueWriteOnMain(_ data: Data) {
        guard !isClosed, let ch = channel, ch.isOpen() else { return }
        let mtu = max(64, Int(ch.getMTU()))
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + mtu)
            let chunk = Data(data[data.index(data.startIndex, offsetBy: offset)..<data.index(data.startIndex, offsetBy: end)])
            writeQueue.append(chunk)
            offset = end
        }
        pumpWriteQueueOnMain()
    }

    @MainActor
    private func pumpWriteQueueOnMain() {
        guard !isClosed, !writeInFlight, let ch = channel, ch.isOpen(), !writeQueue.isEmpty else { return }
        let chunk = writeQueue.removeFirst()
        let box = WriteBufferBox(data: chunk)
        let refcon = Unmanaged.passRetained(box).toOpaque()
        writeInFlight = true
        let status = ch.writeAsync(box.pointer, length: UInt16(box.count), refcon: refcon)
        if status != kIOReturnSuccess {
            Unmanaged<WriteBufferBox>.fromOpaque(refcon).release()
            writeInFlight = false
            handleUnexpectedCloseOnMain(Error.writeFailed(status))
        }
    }

    /// 强捕获 self，确保即使调用方立刻把 activeLink 置 nil，RFCOMM 通道也必定关闭且清掉 delegate
    public func close() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.closeOnMain() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.closeOnMain() }
            }
        }
    }

    @MainActor
    private func closeOnMain() {
        if isClosed { return }
        isClosed = true

        sdpTimeoutWork?.cancel()
        sdpTimeoutWork = nil
        if let pending = sdpContinuation {
            sdpContinuation = nil
            pending.resume(throwing: Error.cancelled)
        }

        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        if let pending = openContinuation {
            openContinuation = nil
            pending.resume(throwing: Error.cancelled)
        }

        writeQueue.removeAll()
        writeInFlight = false
        onBytes = nil
        onClosed = nil

        channel?.setDelegate(nil)
        channel?.close()
        channel = nil

        // 仅当底层基带连接是由本 App 新建时才断开，避免误断眼镜 A2DP 音频
        if !wasAlreadyConnected {
            device?.closeConnection()
        }
        device = nil
    }

    @MainActor
    private func handleUnexpectedCloseOnMain(_ error: Swift.Error?) {
        guard !isClosed else { return }
        isClosed = true
        writeQueue.removeAll()
        writeInFlight = false
        channel?.setDelegate(nil)
        channel?.close()
        channel = nil
        let cb = onClosed
        onBytes = nil
        onClosed = nil
        cb?(error)
    }

    // MARK: - SDP Async Callback (ObjC selector required by IOBluetoothDevice.performSDPQuery)

    @objc public func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sdpTimeoutWork?.cancel()
            self.sdpTimeoutWork = nil
            guard let pending = self.sdpContinuation else { return }
            self.sdpContinuation = nil
            if self.isClosed {
                pending.resume(throwing: Error.cancelled)
            } else if status == kIOReturnSuccess {
                pending.resume(returning: ())
            } else {
                pending.resume(throwing: Error.sdpQueryFailed(status))
            }
        }
    }
}

extension RFCOMMLink: IOBluetoothRFCOMMChannelDelegate {
    public func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.openTimeoutWork?.cancel()
            self.openTimeoutWork = nil
            guard let pending = self.openContinuation else {
                // 如果已超时或已取消，立即关闭迟到的通道避免泄漏
                if self.isClosed {
                    rfcommChannel?.setDelegate(nil)
                    rfcommChannel?.close()
                }
                return
            }
            self.openContinuation = nil
            if self.isClosed {
                rfcommChannel?.setDelegate(nil)
                rfcommChannel?.close()
                pending.resume(throwing: Error.cancelled)
            } else if error == kIOReturnSuccess, let ch = rfcommChannel {
                pending.resume(returning: ch)
            } else {
                rfcommChannel?.setDelegate(nil)
                rfcommChannel?.close()
                self.channel = nil
                pending.resume(throwing: Error.openChannelFailed(error))
            }
        }
    }

    public func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataLength > 0, let dataPointer else { return }
        let chunk = Data(bytes: dataPointer, count: dataLength)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosed, rfcommChannel === self.channel else { return }
            self.onBytes?(chunk)
        }
    }

    public func rfcommChannelWriteComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status error: IOReturn) {
        if let refcon {
            Unmanaged<WriteBufferBox>.fromOpaque(refcon).release()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.writeInFlight = false
            guard !self.isClosed, rfcommChannel === self.channel else { return }
            if error != kIOReturnSuccess {
                self.handleUnexpectedCloseOnMain(Error.writeFailed(error))
                return
            }
            self.pumpWriteQueueOnMain()
        }
    }

    public func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let pending = self.openContinuation {
                self.openTimeoutWork?.cancel()
                self.openTimeoutWork = nil
                self.openContinuation = nil
                pending.resume(throwing: Error.channelClosed)
            }
            guard rfcommChannel === self.channel || self.channel == nil else { return }
            self.handleUnexpectedCloseOnMain(nil)
        }
    }
}

/// IOBluetoothDevice.openConnection(_:) 要求 target 实现的回调；结果由调用方轮询 isConnected() 得到
private final class ClassicConnectTarget: NSObject {
    /// 眼镜已让出：迟到的连接一旦建立就立即断开（仅在主线程读写）
    var closesOnConnect = false

    @objc func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        DispatchQueue.main.async { [self] in
            guard closesOnConnect, status == kIOReturnSuccess else { return }
            _ = device?.closeConnection()
        }
    }
}

/// 让出态经典蓝牙与音频守护：零轮询监听系统蓝牙连接和默认音频输出变更，阻止眼镜偷偷回连 Mac 抢走声音
private final class ClassicYieldGuard: NSObject {
    private var active = false
    private var targetAddress: String?
    private var log: ((String) -> Void)?
    private var connectNotification: IOBluetoothUserNotification?
    private var lastKickAtByAddress: [String: ContinuousClock.Instant] = [:]

    @MainActor
    func start(targetAddress: String?, log: ((String) -> Void)?) {
        stop()
        self.active = true
        self.targetAddress = targetAddress
        self.log = log
        self.lastKickAtByAddress.removeAll()

        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(handleBluetoothDeviceConnected(_:device:))
        )

        MacAudioRoute.startOutputGuard { [weak self] notes in
            guard let self, self.active else { return }
            for note in notes {
                self.log?(L("接力守护：\(note)", "Handoff guard: \(note)"))
            }
            // 若系统音频被切到眼镜，顺带再清一次眼镜经典蓝牙连接
            self.kickMatchingConnectedGlasses(reason: "audio-route")
        }
    }

    @MainActor
    func stop() {
        active = false
        connectNotification?.unregister()
        connectNotification = nil
        MacAudioRoute.stopOutputGuard()
        log = nil
        lastKickAtByAddress.removeAll()
    }

    @objc private func handleBluetoothDeviceConnected(_ notification: IOBluetoothUserNotification?, device: IOBluetoothDevice?) {
        guard let device else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.processConnectedDeviceOnMain(device)
            }
        }
    }

    @MainActor
    private func processConnectedDeviceOnMain(_ device: IOBluetoothDevice) {
        guard active else { return }
        guard matchesGlasses(device) else { return }

        let key = (device.addressString ?? device.name ?? "glasses").uppercased()
        let now = ContinuousClock.now
        if let last = lastKickAtByAddress[key], now - last < .milliseconds(1500) {
            return
        }
        lastKickAtByAddress[key] = now

        for note in MacAudioRoute.switchAwayFromGlassesIfNeeded() {
            log?(L("接力守护：\(note)", "Handoff guard: \(note)"))
        }
        guard device.isConnected() else { return }
        let rc = device.closeConnection()
        let devName = device.name ?? device.addressString ?? "glasses"
        log?(L(
            "接力守护：检测到「\(devName)」回连 Mac，已自动断开经典蓝牙（rc=\(rc)）",
            "Handoff guard: \"\(devName)\" reconnected to Mac; disconnected classic Bluetooth (rc=\(rc))"
        ))
    }

    @MainActor
    private func kickMatchingConnectedGlasses(reason: String) {
        let rawList = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        for dev in rawList where dev.isConnected() && matchesGlasses(dev) {
            processConnectedDeviceOnMain(dev)
        }
        if let target = targetAddress,
           let direct = IOBluetoothDevice(addressString: target.replacingOccurrences(of: ":", with: "-")),
           direct.isConnected() {
            processConnectedDeviceOnMain(direct)
        }
        _ = reason
    }

    @MainActor
    private func matchesGlasses(_ device: IOBluetoothDevice) -> Bool {
        if let target = targetAddress,
           let addr = device.addressString?.replacingOccurrences(of: "-", with: ":").uppercased(),
           addr == target {
            return true
        }
        if let name = device.name, MacAudioRoute.isLikelyGlassesName(name) {
            return true
        }
        return false
    }
}

/// 保证传给 IOBluetoothRFCOMMChannel.writeAsync 的缓冲区在 rfcommChannelWriteComplete 回调前一直存活
private final class WriteBufferBox {
    let pointer: UnsafeMutableRawPointer
    let count: Int

    init(data: Data) {
        self.count = data.count
        let mem = UnsafeMutableRawPointer.allocate(byteCount: max(1, data.count), alignment: 1)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress, data.count > 0 {
                mem.copyMemory(from: base, byteCount: data.count)
            }
        }
        self.pointer = mem
    }

    deinit {
        pointer.deallocate()
    }
}

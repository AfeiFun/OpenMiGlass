import CoreBluetooth
import Foundation
import Observation

public struct DiscoveredBleDevice: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let rssi: Int
    public let serviceUUIDs: [String]
    public let alreadyConnectedBySystem: Bool

    public var isLikelyGlasses: Bool {
        let lower = name.lowercased()
        if lower.contains("glass") || lower.contains("眼镜") || lower.contains("o95") || lower.contains("662d") {
            return true
        }
        return serviceUUIDs.contains(where: { $0.uppercased().contains("FE95") || $0.uppercased().contains("FD2D") })
    }
}

public struct DiscoveredCharacteristicInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let serviceUUID: String
    public let uuid: String
    public let properties: [String]
    public let canWrite: Bool
    public let canWriteWithoutResponse: Bool
    public let canNotify: Bool
}

/// 跨 macOS & iOS 的 CoreBluetooth BLE GATT 管理器（已在真实小米 AI 眼镜 O95 上实测验证 FE95 / 005F Write + 005E Notify）
@MainActor
@Observable
public final class BleGattManager: NSObject {
    public var bluetoothState: CBManagerState = .unknown
    public var isScanning = false
    public var discoveredDevices: [DiscoveredBleDevice] = []
    public var connectedPeripheralName: String = ""
    public var connectedPeripheralId: UUID? = nil
    public var isPeripheralConnected: Bool = false
    public var discoveredCharacteristics: [DiscoveredCharacteristicInfo] = []

    /// 保存完整的 (Service, Write, Notify) 三元组，支持通过 BLE 探测仪精确覆盖
    public var selectedServiceUUID: String {
        didSet { UserDefaults.standard.set(selectedServiceUUID, forKey: "ble_service_uuid") }
    }
    public var selectedWriteUUID: String {
        didSet { UserDefaults.standard.set(selectedWriteUUID, forKey: "ble_write_uuid") }
    }
    public var selectedNotifyUUID: String {
        didSet { UserDefaults.standard.set(selectedNotifyUUID, forKey: "ble_notify_uuid") }
    }
    public var probeLogs: [String] = []
    public var onDebugLog: ((String) -> Void)? = nil
    /// 后台持久重连或 iOS CoreBluetooth 状态恢复后，外设重新连上时触发（用于后台静默重建 WearAuthV2 会话）
    public var onBackgroundPeripheralReady: (@MainActor (UUID, String) -> Void)? = nil
    /// 蓝牙开关状态变化回调（脱离 SwiftUI 视图树，供 iOS 纯后台唤醒时监听）
    public var onBluetoothStateChanged: (@MainActor (CBManagerState) -> Void)? = nil
    /// 当前是否正处于后台零耗电持久重连挂起态
    public private(set) var isBackgroundReconnectArmed: Bool = false
    /// 外设尚未被系统连上时，在发起 BLE 连接前先执行（参数为设备名）。
    /// Mac 端用它唤起眼镜的经典蓝牙链路：实测 O95 没有经典链路时，BLE 连接会一直失败到 45s 超时
    public var prepareConnection: (@MainActor (String) async -> Void)? = nil

    public var bluetoothStateText: String {
        switch bluetoothState {
        case .poweredOn: return L("蓝牙已开启", "Bluetooth On")
        case .poweredOff: return L("蓝牙已关闭", "Bluetooth Off")
        case .unauthorized: return L("未授予蓝牙权限", "Bluetooth Unauthorized")
        case .unsupported: return L("设备不支持 BLE", "BLE Unsupported")
        default: return L("蓝牙初始化中…", "Initializing Bluetooth…")
        }
    }

    /// 实测 O95 真机 BLE GATT 通道：Service FE95，0050(Read 版本 3.1.65)，005F(WriteNR)，005E(Notify)
    public static let miWearServiceUUID = CBUUID(string: "FE95")
    public static let miWearAltServiceUUID = CBUUID(string: "FD2D")
    public static let miWearV2WriteUUID = CBUUID(string: "005F")
    public static let miWearV2NotifyUUID = CBUUID(string: "005E")
    public static let miWearV1WriteUUID = CBUUID(string: "0052")
    public static let miWearV1NotifyUUID = CBUUID(string: "0051")

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var targetPeripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var isInspectMode = false
    private var pendingServiceDiscoveryCount = 0
    private var autoScanOnPowerOn = false

    fileprivate weak var activeLink: BLEGattLink?
    private var currentAttemptID: UUID?
    private var openContinuation: CheckedContinuation<Void, Swift.Error>?
    private var openTimeoutWork: DispatchWorkItem?
    private var openRetryWork: DispatchWorkItem?
    private var openRetryReconnectFallbackWork: DispatchWorkItem?
    private var openStage: String = ""
    private var isRetryingConnect = false
    private var backgroundPendingTarget: (id: UUID, name: String, startDelaySeconds: Int)? = nil
    private var pendingRestoredTarget: (id: UUID, name: String)? = nil
    private var pendingBackgroundArmOnPowerOn: (id: UUID, name: String, delay: Int)? = nil
    private var scanAutoStopWork: DispatchWorkItem?

    private var writeQueue: [Data] = []
    private var awaitingWriteWithResponse = false

    private let logTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    public init(restoreIdentifier: String? = nil) {
        self.selectedServiceUUID = UserDefaults.standard.string(forKey: "ble_service_uuid") ?? "FE95"
        self.selectedWriteUUID = UserDefaults.standard.string(forKey: "ble_write_uuid") ?? ""
        self.selectedNotifyUUID = UserDefaults.standard.string(forKey: "ble_notify_uuid") ?? ""
        super.init()
        #if os(iOS)
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
        if let restoreIdentifier, !restoreIdentifier.isEmpty {
            options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier
        }
        self.central = CBCentralManager(delegate: self, queue: .main, options: options)
        #else
        self.central = CBCentralManager(delegate: self, queue: .main)
        #endif
    }

    public func startScan() {
        guard central.state == .poweredOn else {
            autoScanOnPowerOn = true
            appendProbeLog(L("蓝牙尚未就绪（\(bluetoothStateText)），就绪后自动开始扫描…", "Bluetooth not ready (\(bluetoothStateText)); will scan once ready…"))
            return
        }
        autoScanOnPowerOn = false
        discoveredDevices.removeAll()

        let connected = central.retrieveConnectedPeripherals(withServices: [
            Self.miWearServiceUUID,
            Self.miWearAltServiceUUID,
            CBUUID(string: "180A"),
            CBUUID(string: "180F"),
        ])
        var seenIds = Set<UUID>()
        for p in connected where seenIds.insert(p.identifier).inserted {
            peripherals[p.identifier] = p
            let pName = p.name ?? L("已连接小米设备", "Connected Xiaomi Device")
            appendProbeLog("系统已连 BLE：\(pName) (\(p.identifier.uuidString)) state=\(p.state.rawValue)")
            let item = DiscoveredBleDevice(
                id: p.identifier,
                name: pName,
                rssi: 0,
                serviceUUIDs: ["FE95"],
                alreadyConnectedBySystem: true
            )
            discoveredDevices.append(item)
        }

        isScanning = true
        appendProbeLog(L("开始扫描附近 BLE 设备（已并入 \(seenIds.count) 台系统已连外设）…", "Scanning nearby BLE devices (\(seenIds.count) system-connected merged)…"))
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanAutoStopWork?.cancel()
        let stopWork = DispatchWorkItem { [weak self] in
            guard let self, self.isScanning else { return }
            self.appendProbeLog(L("扫描 30s 自动停止（省电）", "Auto-stopped BLE scan after 30s"))
            self.stopScan()
        }
        scanAutoStopWork = stopWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: stopWork)
    }

    public func stopScan() {
        autoScanOnPowerOn = false
        scanAutoStopWork?.cancel()
        scanAutoStopWork = nil
        guard isScanning else { return }
        central.stopScan()
        isScanning = false
        appendProbeLog(L("已停止扫描", "Scan stopped"))
    }

    public func inspectPeripheral(id: UUID) {
        guard central.state == .poweredOn else {
            appendProbeLog(L("蓝牙未开启，无法探测", "Bluetooth is off"))
            return
        }
        guard let p = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
            appendProbeLog(L("未找到外设缓存，请重新扫描", "Peripheral not found; please scan again"))
            return
        }
        stopScan()
        cancelPendingOpen(error: makeError(L("被新的探测操作中断", "Interrupted by new inspection")))
        disconnectCurrentPeripheral(notifyLink: false)

        peripherals[id] = p
        isInspectMode = true
        discoveredCharacteristics.removeAll()
        targetPeripheral = p
        connectedPeripheralId = id
        connectedPeripheralName = p.name ?? id.uuidString
        isPeripheralConnected = (p.state == .connected)
        p.delegate = self
        appendProbeLog(L("正在连接 BLE 外设：\(connectedPeripheralName)…", "Connecting to BLE peripheral: \(connectedPeripheralName)…"))
        central.connect(p, options: nil)
    }

    public func disconnectPeripheral() {
        cancelPendingOpen(error: makeError(L("连接已手动断开", "Connection closed")))
        disconnectCurrentPeripheral(notifyLink: false)
    }

    /// 供 BLE 探测仪发送 WearTransport V2 L1 Start Config 握手帧（实测 O95 FE95/005F 立即在 005E 回 30B 配置帧）
    public func sendVersionProbe() {
        let frame = WearTransport.v2StartFrame()
        appendProbeLog("→ V2 L1 Start: \(Proto.hex(frame))")
        do {
            try enqueueWrite(frame)
        } catch {
            appendProbeLog(L("发送失败：\(error.localizedDescription)", "Write failed: \(error.localizedDescription)"))
        }
    }

    public func selectWriteCharacteristic(serviceUUID: String, charUUID: String) {
        selectedServiceUUID = serviceUUID
        selectedWriteUUID = charUUID
        applySelectedCharacteristics()
    }

    public func selectNotifyCharacteristic(serviceUUID: String, charUUID: String) {
        selectedServiceUUID = serviceUUID
        selectedNotifyUUID = charUUID
        applySelectedCharacteristics()
    }

    public func applySelectedCharacteristics() {
        guard let p = targetPeripheral, p.state == .connected else { return }
        if let oldNotify = notifyChar, oldNotify.isNotifying {
            p.setNotifyValue(false, for: oldNotify)
        }
        writeChar = nil
        notifyChar = nil

        let targetSvc = selectedServiceUUID.isEmpty ? nil : CBUUID(string: selectedServiceUUID)
        let targetW = selectedWriteUUID.isEmpty ? nil : CBUUID(string: selectedWriteUUID)
        let targetN = selectedNotifyUUID.isEmpty ? nil : CBUUID(string: selectedNotifyUUID)

        for svc in p.services ?? [] {
            if let targetSvc, svc.uuid != targetSvc { continue }
            for ch in svc.characteristics ?? [] {
                if let targetW, ch.uuid == targetW { writeChar = ch }
                if let targetN, ch.uuid == targetN {
                    notifyChar = ch
                    if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                        p.setNotifyValue(true, for: ch)
                    }
                }
            }
        }
        appendProbeLog("Locked Service=\(selectedServiceUUID) Write=\(writeChar?.uuid.uuidString ?? "nil") Notify=\(notifyChar?.uuid.uuidString ?? "nil")")
    }

    public func makeBluetoothLink(for peripheralId: UUID, name: String) -> BLEGattLink {
        BLEGattLink(manager: self, peripheralId: peripheralId, displayName: name)
    }

    public func resetSavedCharacteristics() {
        selectedServiceUUID = ""
        selectedWriteUUID = ""
        selectedNotifyUUID = ""
        discoveredCharacteristics = []
    }

    public func retrievePeripheralName(id: UUID) -> String? {
        if let p = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first {
            peripherals[id] = p
            return p.name
        }
        return nil
    }

    /// 挂起 iOS 后台零耗电持久 BLE 重连（不设超时）：
    /// 若传入 startDelaySeconds > 0，则通过 CBConnectPeripheralOptionStartDelayKey 把退避计时交给 iOS bluetoothd，
    /// 绝不在 App 进程内 sleep，防止超过 iOS 后台 ~10s 唤醒时间配额导致重连永久丢失。
    public func armBackgroundReconnect(for peripheralId: UUID, name: String, startDelaySeconds: Int = 0) {
        guard activeLink == nil, currentAttemptID == nil else {
            appendProbeLog("Skip armBackgroundReconnect: active link or connect attempt still in progress")
            return
        }
        isInspectMode = false
        guard central.state == .poweredOn else {
            pendingBackgroundArmOnPowerOn = (peripheralId, name, startDelaySeconds)
            isBackgroundReconnectArmed = true
            appendProbeLog(L("蓝牙初始化中，就绪后自动挂起后台重连：\(name)", "Will arm background reconnect when Bluetooth powers on: \(name)"))
            return
        }
        pendingBackgroundArmOnPowerOn = nil
        guard let p = peripherals[peripheralId] ?? central.retrievePeripherals(withIdentifiers: [peripheralId]).first else {
            appendProbeLog(L("未找到已配对眼镜外设，无法挂起后台重连", "Saved peripheral not found for background reconnect"))
            return
        }
        peripherals[peripheralId] = p
        p.delegate = self

        if p.state == .connected && startDelaySeconds <= 0 {
            isBackgroundReconnectArmed = false
            backgroundPendingTarget = nil
            appendProbeLog(L("后台检测到眼镜已连上，准备恢复会话：\(name)", "Glasses already connected in background; restoring session: \(name)"))
            onBackgroundPeripheralReady?(peripheralId, p.name ?? name)
            return
        }

        backgroundPendingTarget = (peripheralId, p.name ?? name, max(0, startDelaySeconds))
        isBackgroundReconnectArmed = true
        #if os(iOS)
        var options: [String: Any] = [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true]
        if startDelaySeconds > 0 {
            options[CBConnectPeripheralOptionStartDelayKey] = NSNumber(value: startDelaySeconds)
        }
        appendProbeLog(
            startDelaySeconds > 0
                ? L("已向系统挂起后台持久重连（系统延迟 \(startDelaySeconds)s）：\(p.name ?? name)", "Armed system-delayed (\(startDelaySeconds)s) background reconnect for \(p.name ?? name)")
                : L("已挂起后台零耗电持久重连：\(p.name ?? name)（眼镜唤醒后将自动连回）", "Armed background persistent reconnect for \(p.name ?? name)")
        )
        central.connect(p, options: options)
        #else
        appendProbeLog(L("已挂起后台零耗电持久重连：\(p.name ?? name)", "Armed background persistent reconnect for \(p.name ?? name)"))
        central.connect(p, options: nil)
        #endif
    }

    /// 显式断开指定外设的底层 BLE 连接（用于后台状态恢复出已遗忘的旧外设时彻底断链，不误伤其他已挂起的新眼镜）
    public func cancelPeripheralConnection(id: UUID) {
        if backgroundPendingTarget?.id == id {
            backgroundPendingTarget = nil
            isBackgroundReconnectArmed = false
        }
        if pendingRestoredTarget?.id == id {
            pendingRestoredTarget = nil
        }
        if pendingBackgroundArmOnPowerOn?.id == id {
            pendingBackgroundArmOnPowerOn = nil
        }
        if targetPeripheral?.identifier == id {
            targetPeripheral = nil
            isPeripheralConnected = false
        }
        if connectedPeripheralId == id {
            connectedPeripheralId = nil
            connectedPeripheralName = ""
        }
        if let p = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first {
            central.cancelPeripheralConnection(p)
        }
    }

    /// 取消后台持久重连挂起态（用户主动断开/忘记时需 cancelPendingConnection=true，避免后台继续连回）
    public func disarmBackgroundReconnect(cancelPendingConnection: Bool = false) {
        let pending = backgroundPendingTarget
        backgroundPendingTarget = nil
        pendingBackgroundArmOnPowerOn = nil
        pendingRestoredTarget = nil
        isBackgroundReconnectArmed = false
        if cancelPendingConnection, let id = pending?.id, let p = peripherals[id] {
            central.cancelPeripheralConnection(p)
            appendProbeLog(L("已取消后台持久重连挂起", "Disarmed background persistent reconnect"))
        }
    }

    // MARK: - Link Open / Close / Write (Internal to BLEGattLink)

    fileprivate func prepareIfNeeded(_ link: BLEGattLink) async throws {
        guard let prepareConnection, central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.miWearServiceUUID, Self.miWearAltServiceUUID])
        guard !connected.contains(where: { $0.identifier == link.peripheralId }) else { return }
        await prepareConnection(link.displayName)
        try Task.checkCancellation()
    }

    fileprivate func openLink(_ link: BLEGattLink) async throws {
        guard central.state == .poweredOn else {
            throw makeError(L("蓝牙尚未开启（\(bluetoothStateText)）", "Bluetooth not ready (\(bluetoothStateText))"))
        }

        // 若前台/后台正式接管连接，先记录旧挂起是否带有 StartDelay，再清理挂起标记（保留同设备已建好的底层链路）
        let pendingBgDelay = (backgroundPendingTarget?.id == link.peripheralId) ? (backgroundPendingTarget?.startDelaySeconds ?? 0) : 0
        disarmBackgroundReconnect(cancelPendingConnection: false)
        cancelPendingOpen(error: makeError(L("被新连接请求取代", "Superseded by a new connection attempt")))
        if let prev = targetPeripheral, prev.identifier != link.peripheralId || prev.state == .disconnecting {
            disconnectCurrentPeripheral(notifyLink: false)
        }
        activeLink = link

        guard let p = peripherals[link.peripheralId] ?? central.retrievePeripherals(withIdentifiers: [link.peripheralId]).first else {
            activeLink = nil
            throw makeError(L("未找到 BLE 外设，请先扫描附近眼镜", "BLE peripheral not found. Please scan first"))
        }
        peripherals[link.peripheralId] = p

        if targetPeripheral?.identifier == link.peripheralId,
           p.state == .connected,
           writeChar != nil,
           let n = notifyChar,
           n.isNotifying {
            return
        }

        let attemptID = UUID()
        currentAttemptID = attemptID

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Swift.Error>) in
                self.openContinuation = cont
                self.stopScan()
                self.isInspectMode = false
                self.discoveredCharacteristics.removeAll()
                self.writeChar = nil
                self.notifyChar = nil
                self.writeQueue.removeAll()
                self.awaitingWriteWithResponse = false
                self.pendingServiceDiscoveryCount = 0
                self.targetPeripheral = p
                self.connectedPeripheralId = p.identifier
                self.connectedPeripheralName = p.name ?? link.displayName
                self.isPeripheralConnected = (p.state == .connected)
                self.openStage = p.state == .connected ? "discoverServices" : "didConnect"
                self.isRetryingConnect = false
                p.delegate = self

                let timeout = DispatchWorkItem { [weak self] in
                    guard let self, self.currentAttemptID == attemptID else { return }
                    let stageHint: String
                    if self.openStage == "didConnect" {
                        stageHint = L(
                            "BLE 等待外设连接超时（30s）：眼镜可能已休眠或经典蓝牙未连上本机。请合拢再展开镜腿唤醒（或在系统「设置 → 蓝牙」点一下眼镜）后重试",
                            "BLE connect timed out (30s): glasses may be asleep or disconnected from system Bluetooth. Wake the glasses or tap them in Settings → Bluetooth and retry"
                        )
                    } else {
                        stageHint = L(
                            "BLE 通道初始化超时（30s，卡在 \(self.openStage)），请重试或在「BLE 探测仪」检查服务状态",
                            "BLE GATT setup timed out (30s at \(self.openStage)). Please retry"
                        )
                    }
                    self.failOpenAttempt(attemptID: attemptID, error: self.makeError(stageHint))
                }
                self.openTimeoutWork = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)

                if p.state == .connected {
                    let targetSvcs: [CBUUID] = self.selectedServiceUUID.isEmpty
                        ? [Self.miWearServiceUUID]
                        : [CBUUID(string: self.selectedServiceUUID)]
                    self.appendProbeLog(L("复用已连外设，定向发现 \(targetSvcs.map(\.uuidString).joined(separator: ","))…", "Reusing connected peripheral, discovering \(targetSvcs.map(\.uuidString).joined(separator: ","))…"))
                    p.discoverServices(targetSvcs)
                } else {
                    if p.state == .connecting && pendingBgDelay > 0 {
                        // 旧挂起连接带有系统 StartDelay（5–60s），前台/手动接管时不等待倒计时，取消后立刻无延迟重连
                        self.appendProbeLog(L("旧后台连接带 \(pendingBgDelay)s 系统延迟，正在取消并立即无延迟重连：\(self.connectedPeripheralName)…", "Cancelling delayed (\(pendingBgDelay)s) background connect and reconnecting immediately: \(self.connectedPeripheralName)…"))
                        self.isRetryingConnect = true
                        self.central.cancelPeripheralConnection(p)
                        let fallback = DispatchWorkItem { [weak self] in
                            guard let self, self.currentAttemptID == attemptID, self.openStage == "didConnect", self.targetPeripheral === p, self.isRetryingConnect else { return }
                            self.isRetryingConnect = false
                            self.central.connect(p, options: nil)
                        }
                        self.openRetryReconnectFallbackWork?.cancel()
                        self.openRetryReconnectFallbackWork = fallback
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: fallback)
                    } else if p.state == .connecting {
                        // 延迟为 0 时直接沿用后台挂起或待定中的连接，避免先 cancel 触发迟到的 didDisconnectPeripheral 误杀本次连接
                        self.appendProbeLog(L("沿用待定中的 BLE 连接：\(self.connectedPeripheralName) (state=1)…", "Adopting pending BLE connection: \(self.connectedPeripheralName) (state=1)…"))
                    } else {
                        self.appendProbeLog(L("正在建立 BLE 连接：\(self.connectedPeripheralName) (state=\(p.state.rawValue))…", "Connecting BLE: \(self.connectedPeripheralName) (state=\(p.state.rawValue))…"))
                        self.central.connect(p, options: nil)
                    }
                    // 12 秒仍未收到 didConnect 时取消并重新发起一次连接，绕开 iOS CoreBluetooth 偶发挂起
                    let retry = DispatchWorkItem { [weak self] in
                        guard let self, self.currentAttemptID == attemptID, self.openStage == "didConnect", self.targetPeripheral === p else { return }
                        self.appendProbeLog(L("12s 未收到外设响应，正在重新发起 BLE 连接…", "No didConnect after 12s; retrying BLE connect…"))
                        self.isRetryingConnect = true
                        self.central.cancelPeripheralConnection(p)
                        // 若 cancel 触发了 didDisconnectPeripheral，会在回调里立刻清标志并重连；否则 0.5s 后兜底重连
                        let fallback = DispatchWorkItem { [weak self] in
                            guard let self, self.currentAttemptID == attemptID, self.openStage == "didConnect", self.targetPeripheral === p, self.isRetryingConnect else { return }
                            self.isRetryingConnect = false
                            self.central.connect(p, options: nil)
                        }
                        self.openRetryReconnectFallbackWork?.cancel()
                        self.openRetryReconnectFallbackWork = fallback
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: fallback)
                    }
                    self.openRetryWork = retry
                    DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: retry)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failOpenAttempt(attemptID: attemptID, error: CancellationError())
            }
        }
    }

    fileprivate func closeLink(_ link: BLEGattLink) {
        guard activeLink === link else { return }
        activeLink = nil
        cancelPendingOpen(error: makeError(L("连接已关闭", "Connection closed")))
        disconnectCurrentPeripheral(notifyLink: false)
    }

    fileprivate func currentMaxWriteLength() -> Int {
        guard let p = targetPeripheral, let ch = writeChar else { return 180 }
        let type: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        return max(20, p.maximumWriteValueLength(for: type))
    }

    fileprivate func enqueueWrite(_ data: Data) throws {
        guard let p = targetPeripheral, p.state == .connected else {
            throw makeError(L("BLE 外设未连接", "BLE peripheral not connected"))
        }
        guard let ch = writeChar else {
            throw makeError(L("未选定可写特征，请进入「BLE GATT 探测仪」选择", "No writable characteristic selected. Configure it in BLE GATT Inspector"))
        }
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let chunkSize = max(20, p.maximumWriteValueLength(for: writeType))
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + chunkSize)
            let chunk = Data(data[data.index(data.startIndex, offsetBy: offset)..<data.index(data.startIndex, offsetBy: end)])
            writeQueue.append(chunk)
            offset = end
        }
        pumpWriteQueue()
    }

    private func pumpWriteQueue() {
        guard let p = targetPeripheral, p.state == .connected, let ch = writeChar else {
            writeQueue.removeAll()
            awaitingWriteWithResponse = false
            return
        }
        let useWithoutResponse = ch.properties.contains(.writeWithoutResponse)
        if useWithoutResponse {
            while !writeQueue.isEmpty && p.canSendWriteWithoutResponse {
                let chunk = writeQueue.removeFirst()
                p.writeValue(chunk, for: ch, type: .withoutResponse)
            }
        } else {
            guard !awaitingWriteWithResponse, !writeQueue.isEmpty else { return }
            let chunk = writeQueue.removeFirst()
            awaitingWriteWithResponse = true
            p.writeValue(chunk, for: ch, type: .withResponse)
        }
    }

    private func resolveCharacteristicsAndSubscribe(on peripheral: CBPeripheral) {
        let services = peripheral.services ?? []
        var matched: (service: CBService, write: CBCharacteristic, notify: CBCharacteristic)?

        // 1. 优先匹配用户保存的完整 (Service, Write, Notify) 三元组
        if !selectedWriteUUID.isEmpty && !selectedNotifyUUID.isEmpty {
            let targetW = CBUUID(string: selectedWriteUUID)
            let targetN = CBUUID(string: selectedNotifyUUID)
            let targetS = selectedServiceUUID.isEmpty ? nil : CBUUID(string: selectedServiceUUID)
            for svc in services {
                if let targetS, svc.uuid != targetS { continue }
                let chars = svc.characteristics ?? []
                if let w = chars.first(where: { $0.uuid == targetW }),
                   let n = chars.first(where: { $0.uuid == targetN }) {
                    matched = (svc, w, n)
                    break
                }
            }
        }

        // 2. 匹配小米 FE95 / FD2D 实测 V2 (005F Write / 005E Notify) 或 V1 (0052 / 0051)
        if matched == nil {
            let knownPairs: [(CBUUID, CBUUID)] = [
                (Self.miWearV2WriteUUID, Self.miWearV2NotifyUUID),
                (Self.miWearV1WriteUUID, Self.miWearV1NotifyUUID),
            ]
            for svc in services where svc.uuid == Self.miWearServiceUUID || svc.uuid == Self.miWearAltServiceUUID {
                let chars = svc.characteristics ?? []
                for (wUUID, nUUID) in knownPairs {
                    if let w = chars.first(where: { $0.uuid == wUUID }),
                       let n = chars.first(where: { $0.uuid == nUUID }) {
                        matched = (svc, w, n)
                        break
                    }
                }
                if matched != nil { break }
            }
        }

        // 3. 仅在小米已知 Service (FE95 / FD2D) 内兜底配对同一服务下的 Write + Notify
        if matched == nil {
            for svc in services where svc.uuid == Self.miWearServiceUUID || svc.uuid == Self.miWearAltServiceUUID {
                let chars = svc.characteristics ?? []
                if let w = chars.first(where: { $0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write) }),
                   let n = chars.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }) {
                    matched = (svc, w, n)
                    break
                }
            }
        }

        guard let pair = matched else {
            appendProbeLog(L("未自动匹配到眼镜 GATT 读写特征，请到探测仪手动指定", "Could not auto-match GATT Write/Notify characteristics; please pick them in BLE Inspector"))
            if let attempt = currentAttemptID {
                failOpenAttempt(
                    attemptID: attempt,
                    error: makeError(L("未自动识别到眼镜 GATT 读写特征，请打开「BLE GATT 探测仪」手动选择", "Could not auto-detect glasses GATT characteristics. Open BLE GATT Inspector to select Write & Notify"))
                )
            }
            return
        }

        writeChar = pair.write
        notifyChar = pair.notify
        selectedServiceUUID = pair.service.uuid.uuidString
        selectedWriteUUID = pair.write.uuid.uuidString
        selectedNotifyUUID = pair.notify.uuid.uuidString

        appendProbeLog("Matched Service=\(pair.service.uuid.uuidString) Write=\(pair.write.uuid.uuidString) Notify=\(pair.notify.uuid.uuidString)")

        if pair.notify.isNotifying {
            succeedOpenAttempt()
        } else {
            openStage = "discoverDescriptors"
            // macOS CoreBluetooth 若未先 discoverDescriptors 加载 0x2902 CCCD 句柄，
            // 直接 setNotifyValue(true) 可能导致 didUpdateNotificationStateFor 永久挂起。
            peripheral.discoverDescriptors(for: pair.notify)
        }
    }

    private func succeedOpenAttempt() {
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        openRetryWork?.cancel()
        openRetryWork = nil
        openRetryReconnectFallbackWork?.cancel()
        openRetryReconnectFallbackWork = nil
        currentAttemptID = nil
        openStage = ""
        isRetryingConnect = false
        guard let cont = openContinuation else { return }
        openContinuation = nil
        appendProbeLog("BLE Ready: MTU=\(currentMaxWriteLength())")
        cont.resume(returning: ())
    }

    private func failOpenAttempt(attemptID: UUID, error: Swift.Error) {
        guard currentAttemptID == attemptID else { return }
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        openRetryWork?.cancel()
        openRetryWork = nil
        openRetryReconnectFallbackWork?.cancel()
        openRetryReconnectFallbackWork = nil
        currentAttemptID = nil
        openStage = ""
        isRetryingConnect = false
        let cont = openContinuation
        openContinuation = nil
        disconnectCurrentPeripheral(notifyLink: false)
        activeLink = nil
        cont?.resume(throwing: error)
    }

    private func cancelPendingOpen(error: Swift.Error) {
        openTimeoutWork?.cancel()
        openTimeoutWork = nil
        openRetryWork?.cancel()
        openRetryWork = nil
        openRetryReconnectFallbackWork?.cancel()
        openRetryReconnectFallbackWork = nil
        currentAttemptID = nil
        openStage = ""
        isRetryingConnect = false
        if let cont = openContinuation {
            openContinuation = nil
            cont.resume(throwing: error)
        }
    }

    private func disconnectCurrentPeripheral(notifyLink: Bool, error: Swift.Error? = nil) {
        if let p = targetPeripheral {
            p.delegate = nil
            central.cancelPeripheralConnection(p)
        }
        targetPeripheral = nil
        connectedPeripheralId = nil
        connectedPeripheralName = ""
        isPeripheralConnected = false
        writeChar = nil
        notifyChar = nil
        writeQueue.removeAll()
        awaitingWriteWithResponse = false
        pendingServiceDiscoveryCount = 0
        if notifyLink {
            let link = activeLink
            activeLink = nil
            link?.notifyClosed(error)
        }
    }

    private func makeError(_ message: String, code: Int = -1) -> NSError {
        NSError(domain: "BLEGattLink", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func appendProbeLog(_ line: String) {
        let stamped = "\(logTimeFormatter.string(from: Date())) \(line)"
        probeLogs.append(stamped)
        if probeLogs.count > 200 { probeLogs.removeFirst(probeLogs.count - 200) }
        onDebugLog?(stamped)
    }
}

extension BleGattManager: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    #if os(iOS)
    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], !restored.isEmpty else {
            return
        }
        for p in restored {
            peripherals[p.identifier] = p
            p.delegate = self
            let name = p.name ?? p.identifier.uuidString
            appendProbeLog(L("iOS 后台状态恢复外设：\(name) (state=\(p.state.rawValue))", "iOS restored BLE peripheral: \(name) (state=\(p.state.rawValue))"))
        }
        if let primary = restored.first(where: {
            let lower = ($0.name ?? "").lowercased()
            return lower.contains("glass") || ($0.name ?? "").contains("眼镜") || lower.contains("o95")
        }) ?? restored.first {
            let name = primary.name ?? "Xiaomi AI Glasses"
            if primary.state == .connected {
                pendingRestoredTarget = (primary.identifier, name)
            } else {
                backgroundPendingTarget = (primary.identifier, name, 0)
                isBackgroundReconnectArmed = true
            }
        }
    }
    #endif

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        onBluetoothStateChanged?(central.state)
        if central.state == .poweredOn {
            if autoScanOnPowerOn {
                startScan()
            }
            if let restored = pendingRestoredTarget {
                pendingRestoredTarget = nil
                appendProbeLog(L("蓝牙就绪，正在接管后台恢复的眼镜会话：\(restored.name)", "Bluetooth on; attaching restored session: \(restored.name)"))
                onBackgroundPeripheralReady?(restored.id, restored.name)
            } else if let pendingArm = pendingBackgroundArmOnPowerOn {
                pendingBackgroundArmOnPowerOn = nil
                armBackgroundReconnect(for: pendingArm.id, name: pendingArm.name, startDelaySeconds: pendingArm.delay)
            }
        } else {
            isScanning = false
            isBackgroundReconnectArmed = false
            backgroundPendingTarget = nil
            pendingRestoredTarget = nil
            let err = makeError(bluetoothStateText)
            cancelPendingOpen(error: err)
            disconnectCurrentPeripheral(notifyLink: true, error: err)
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        var svcSet = Set((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.uuidString) ?? [])
        // 小米 AI 眼镜 O95 将 FE95 放在 ServiceData 中而非 ServiceUUIDs 中，必须合并识别！
        if let svcData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            for k in svcData.keys { svcSet.insert(k.uuidString) }
        }
        let svcUUIDs = Array(svcSet).sorted()

        // 过滤无名且非小米服务的外设，保持列表干净
        let displayName = name.isEmpty ? L("未命名设备", "Unnamed Device") : name
        if name.isEmpty && svcUUIDs.isEmpty { return }

        peripherals[peripheral.identifier] = peripheral
        let item = DiscoveredBleDevice(
            id: peripheral.identifier,
            name: displayName,
            rssi: RSSI.intValue,
            serviceUUIDs: svcUUIDs,
            alreadyConnectedBySystem: peripheral.state == .connected
        )
        let isNew = !discoveredDevices.contains(where: { $0.id == item.id })
        if isNew && (item.isLikelyGlasses || displayName.lowercased().contains("xiaomi")) {
            appendProbeLog("扫到 BLE：\(displayName) (\(peripheral.identifier.uuidString)) rssi=\(RSSI.intValue) svcs=\(svcUUIDs.joined(separator: ","))")
        }
        if let idx = discoveredDevices.firstIndex(where: { $0.id == item.id }) {
            discoveredDevices[idx] = item
        } else {
            discoveredDevices.append(item)
            discoveredDevices.sort { a, b in
                let aGlass = a.name.lowercased().contains("glass") || a.name.contains("眼镜")
                let bGlass = b.name.lowercased().contains("glass") || b.name.contains("眼镜")
                if aGlass != bGlass { return aGlass }
                if a.isLikelyGlasses != b.isLikelyGlasses { return a.isLikelyGlasses }
                if a.alreadyConnectedBySystem != b.alreadyConnectedBySystem { return a.alreadyConnectedBySystem }
                return a.rssi > b.rssi
            }
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // 1. 后台零耗电持久重连命中：交由上层静默重建 WearAuthV2 会话
        if currentAttemptID == nil && !isInspectMode,
           let bg = backgroundPendingTarget,
           peripheral.identifier == bg.id {
            backgroundPendingTarget = nil
            isBackgroundReconnectArmed = false
            targetPeripheral = peripheral
            connectedPeripheralId = peripheral.identifier
            connectedPeripheralName = peripheral.name ?? bg.name
            isPeripheralConnected = true
            peripheral.delegate = self
            appendProbeLog(L("后台持久重连成功，正在自动恢复加密会话：\(connectedPeripheralName)", "Background reconnect connected; restoring WearAuthV2: \(connectedPeripheralName)"))
            onBackgroundPeripheralReady?(peripheral.identifier, connectedPeripheralName)
            return
        }

        guard peripheral.identifier == targetPeripheral?.identifier else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        openRetryWork?.cancel()
        openRetryWork = nil
        openRetryReconnectFallbackWork?.cancel()
        openRetryReconnectFallbackWork = nil
        isRetryingConnect = false
        openStage = "discoverServices"
        isPeripheralConnected = true
        if isInspectMode {
            appendProbeLog(L("已连上 \(peripheral.name ?? peripheral.identifier.uuidString)，正在发现全部 GATT 服务…", "Connected to \(peripheral.name ?? peripheral.identifier.uuidString), discovering all GATT services…"))
            peripheral.discoverServices(nil)
        } else {
            // 正常连接时只定向发现目标 Service（默认 FE95），把发现耗时从 4s 压缩到 <0.3s，避免触发 O95 固件 4s 未握手断连超时！
            let targetSvcs: [CBUUID] = selectedServiceUUID.isEmpty
                ? [Self.miWearServiceUUID]
                : [CBUUID(string: selectedServiceUUID)]
            appendProbeLog(L("已连上 \(peripheral.name ?? peripheral.identifier.uuidString)，定向发现 \(targetSvcs.map(\.uuidString).joined(separator: ","))…", "Connected, discovering \(targetSvcs.map(\.uuidString).joined(separator: ","))…"))
            peripheral.discoverServices(targetSvcs)
        }
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Swift.Error?) {
        // 后台持久重连失败时自动延迟 5 秒重新挂起，避免 isBackgroundReconnectArmed 停在假 true 状态
        if currentAttemptID == nil && !isInspectMode,
           let bg = backgroundPendingTarget,
           peripheral.identifier == bg.id {
            let reason = error?.localizedDescription ?? "unknown"
            appendProbeLog(L("后台持久重连失败（\(reason)），立即向系统挂起延迟 5s 重连…", "Background reconnect failed (\(reason)); re-arming with 5s system delay…"))
            backgroundPendingTarget = nil
            isBackgroundReconnectArmed = false
            // 立即向 iOS bluetoothd 挂起带 5s 系统延迟的连接，不在后台进程里 asyncAfter 等待
            armBackgroundReconnect(for: bg.id, name: bg.name, startDelaySeconds: 5)
            return
        }
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        let err = error ?? makeError(L("BLE 连接失败", "BLE connection failed"))
        appendProbeLog(L("连接失败：\(err.localizedDescription)", "Connect failed: \(err.localizedDescription)"))
        if let attempt = currentAttemptID {
            failOpenAttempt(attemptID: attempt, error: err)
        } else {
            disconnectCurrentPeripheral(notifyLink: false)
        }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Swift.Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        if isRetryingConnect {
            isRetryingConnect = false
            openRetryReconnectFallbackWork?.cancel()
            openRetryReconnectFallbackWork = nil
            appendProbeLog("Cancel callback received during retry; re-issuing BLE connect now")
            if currentAttemptID != nil && openStage == "didConnect" {
                central.connect(peripheral, options: nil)
            }
            return
        }
        appendProbeLog(L("BLE 外设已断开\(error.map { "：\($0.localizedDescription)" } ?? "")", "BLE disconnected\(error.map { ": \($0.localizedDescription)" } ?? "")"))
        if let attempt = currentAttemptID {
            failOpenAttempt(attemptID: attempt, error: error ?? makeError(L("外设在握手中途断开", "Peripheral disconnected during setup")))
        } else {
            disconnectCurrentPeripheral(notifyLink: true, error: error)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Swift.Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        if let error {
            appendProbeLog(L("发现服务失败：\(error.localizedDescription)", "Service discovery failed: \(error.localizedDescription)"))
            if let attempt = currentAttemptID { failOpenAttempt(attemptID: attempt, error: error) }
            return
        }
        let services = peripheral.services ?? []
        appendProbeLog(L("共发现 \(services.count) 个 Service", "Discovered \(services.count) service(s)"))
        if services.isEmpty {
            if let attempt = currentAttemptID {
                failOpenAttempt(attemptID: attempt, error: makeError(L("外设未暴露任何 GATT Service", "Peripheral exposes no GATT services")))
            }
            return
        }
        pendingServiceDiscoveryCount = services.count
        for svc in services {
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Swift.Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        if let error {
            appendProbeLog("Discover chars (\(service.uuid.uuidString)) error: \(error.localizedDescription)")
        } else {
            for ch in service.characteristics ?? [] {
                var props: [String] = []
                if ch.properties.contains(.read) { props.append("Read") }
                if ch.properties.contains(.write) { props.append("Write") }
                if ch.properties.contains(.writeWithoutResponse) { props.append("WriteNR") }
                if ch.properties.contains(.notify) { props.append("Notify") }
                if ch.properties.contains(.indicate) { props.append("Indicate") }

                let info = DiscoveredCharacteristicInfo(
                    id: "\(service.uuid.uuidString)/\(ch.uuid.uuidString)",
                    serviceUUID: service.uuid.uuidString,
                    uuid: ch.uuid.uuidString,
                    properties: props,
                    canWrite: ch.properties.contains(.write),
                    canWriteWithoutResponse: ch.properties.contains(.writeWithoutResponse),
                    canNotify: ch.properties.contains(.notify) || ch.properties.contains(.indicate)
                )
                if !discoveredCharacteristics.contains(where: { $0.id == info.id }) {
                    discoveredCharacteristics.append(info)
                }
            }
        }

        pendingServiceDiscoveryCount = max(0, pendingServiceDiscoveryCount - 1)
        if pendingServiceDiscoveryCount == 0 {
            resolveCharacteristicsAndSubscribe(on: peripheral)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Swift.Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier,
              characteristic === notifyChar else { return }
        if let error {
            appendProbeLog("Discover descriptors (\(characteristic.uuid.uuidString)) warning: \(error.localizedDescription)")
        } else {
            let descIds = (characteristic.descriptors ?? []).map(\.uuid.uuidString).joined(separator: ",")
            appendProbeLog("Descriptors(\(characteristic.uuid.uuidString))=[\(descIds)], subscribing Notify…")
        }
        openStage = "setNotifyValue"
        peripheral.setNotifyValue(true, for: characteristic)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Swift.Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier,
              characteristic === notifyChar else { return }
        if let error {
            appendProbeLog(L("订阅 Notify 失败：\(error.localizedDescription)", "Notify subscription failed: \(error.localizedDescription)"))
            if let attempt = currentAttemptID {
                failOpenAttempt(attemptID: attempt, error: error)
            }
            return
        }
        if characteristic.isNotifying {
            appendProbeLog("Notify active on \(characteristic.uuid.uuidString) (MTU=\(currentMaxWriteLength()))")
            // 立即完成握手进入 L1 Start（不要再干等，避免错过 O95 固件短超时窗口）；
            // 若此刻 MTU 仍是 20B，BleGattManager.enqueueWrite 会自动按当前实时 MTU 分片
            succeedOpenAttempt()
        } else if let attempt = currentAttemptID {
            failOpenAttempt(attemptID: attempt, error: makeError(L("外设拒绝了 Notify 订阅", "Peripheral declined Notify subscription")))
        }
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        pumpWriteQueue()
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Swift.Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier,
              characteristic === writeChar else { return }
        awaitingWriteWithResponse = false
        if let error {
            appendProbeLog(L("写入特征失败：\(error.localizedDescription)", "Characteristic write error: \(error.localizedDescription)"))
            writeQueue.removeAll()
            return
        }
        pumpWriteQueue()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Swift.Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        if let error {
            appendProbeLog(L("特征通知报错：\(error.localizedDescription)", "Characteristic update error: \(error.localizedDescription)"))
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        if activeLink == nil {
            appendProbeLog("← [\(characteristic.uuid.uuidString)] \(Proto.hex(data))")
        }
        guard characteristic === notifyChar else { return }
        activeLink?.deliverBytes(data)
    }
}

/// 跨 macOS & iOS 的 BLE GATT 传输通道（实现 XiaoLinkCore.BluetoothLink）
public final class BLEGattLink: BluetoothLink, @unchecked Sendable {
    public let displayName: String
    public let peripheralId: UUID
    public var address: String { peripheralId.uuidString }
    public var transportKind: BluetoothTransportKind { .bleGatt }

    public var maxWriteChunkSize: Int {
        lock.withLock { cachedMtu }
    }

    private let manager: BleGattManager
    private let lock = NSLock()
    private var cachedMtu: Int = 180
    private var onBytes: (@Sendable (Data) -> Void)?
    private var onClosed: (@Sendable (Swift.Error?) -> Void)?

    public init(manager: BleGattManager, peripheralId: UUID, displayName: String) {
        self.manager = manager
        self.peripheralId = peripheralId
        self.displayName = displayName
    }

    public func open(
        onBytes: @escaping @Sendable (Data) -> Void,
        onClosed: @escaping @Sendable (Swift.Error?) -> Void
    ) async throws {
        lock.withLock {
            self.onBytes = onBytes
            self.onClosed = onClosed
        }
        try await manager.prepareIfNeeded(self)
        try await manager.openLink(self)
        let mtu = await MainActor.run { self.manager.currentMaxWriteLength() }
        lock.withLock { self.cachedMtu = mtu }
    }

    public func write(_ data: Data) throws {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                try? self.manager.enqueueWrite(data)
            }
        }
    }

    public func close() {
        lock.withLock {
            onBytes = nil
            onClosed = nil
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.manager.closeLink(self)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.manager.closeLink(self)
                }
            }
        }
    }

    fileprivate func deliverBytes(_ data: Data) {
        let cb = lock.withLock { onBytes }
        cb?(data)
    }

    fileprivate func notifyClosed(_ error: Swift.Error?) {
        let cb = lock.withLock {
            let c = onClosed
            onBytes = nil
            onClosed = nil
            return c
        }
        cb?(error)
    }
}

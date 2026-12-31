import Foundation
import Observation
import UIKit
import XiaoLinkCore

/// iOS 端接力控制器：由 IOSAppRuntime 驱动，仅在前台监听；负责让出眼镜（含停止后台持久重连）与从其他设备接管眼镜
@MainActor
@Observable
final class IOSHandoffController {
    /// 眼镜已让出，等待用户手动接管。持久化保存：App 被系统回收后重新打开也不会把眼镜抢回来
    private(set) var hasYielded: Bool {
        didSet { UserDefaults.standard.set(hasYielded, forKey: Self.yieldedKey) }
    }
    /// 由哪台设备请求让出；手动让出时为 nil
    private(set) var yieldedToName: String?
    /// 正在接管，用于禁用按钮、防止重复触发
    private(set) var isSwitching = false

    private static let yieldedKey = "handoff_yielded"
    private let model: GlassesAppModel
    private let ble: IOSBleManager
    private let autoReconnect: IOSAutoReconnectController
    private let coordinator: DeviceHandoffCoordinator
    /// 每次让出或接管都会递增；接管等待期间若变化，说明已被新的操作取代
    private var operationID = 0
    private var listeningSince = ContinuousClock.now
    /// 已自动尝试过 AR1 重接管的连接代次，避免同一会话反复循环重连
    private var lastAutoReclaimedGeneration: UInt64 = 0

    init(model: GlassesAppModel, ble: IOSBleManager, autoReconnect: IOSAutoReconnectController) {
        self.model = model
        self.ble = ble
        self.autoReconnect = autoReconnect
        self.coordinator = DeviceHandoffCoordinator(deviceName: UIDevice.current.name)
        self.hasYielded = UserDefaults.standard.bool(forKey: Self.yieldedKey)
        if hasYielded { autoReconnect.userPaused = true }
        coordinator.onLog = { [weak model] in model?.appendLog($0) }
    }

    var peers: [HandoffPeer] { coordinator.discoveredPeers }

    var peerNames: String {
        peers.map(\.name).joined(separator: L("、", ", "))
    }

    /// 前台启动监听与发现；重复调用无副作用
    func start() {
        guard !coordinator.isRunning else { return }
        listeningSince = .now
        coordinator.start(
            encryptKeyHexProvider: { [weak model] in model?.encryptKeyHex ?? "" },
            onRemoteRelease: { [weak self] name in await self?.releaseForPeer(name) }
        )
    }

    /// 进入后台时停止，避免耗电以及监听套接字被系统回收
    func stop() {
        coordinator.stop()
    }

    /// 让出眼镜：先停掉前后台自动重连再断开，保证不会抢连
    func release(requestedBy name: String? = nil) {
        operationID += 1
        isSwitching = false
        hasYielded = true
        yieldedToName = name
        let hadSession = model.isConnected || model.isConnecting
        autoReconnect.pauseByUser(ble: ble)
        model.disconnect()
        // 探测仪等入口建立的裸 BLE 连接不归会话管理，也要一并释放
        if !hadSession && ble.isPeripheralConnected { ble.disconnectPeripheral() }
        model.appendLog(name.map { L("接力：\($0) 正在接管眼镜，本机已断开并停止后台重连", "Handoff: \($0) is taking over; disconnected and stopped background reconnect") }
            ?? L("接力：已让出眼镜，并停止后台重连", "Handoff: glasses released and background reconnect stopped"))
    }

    /// 响应对端请求：推流中断开时，底层链路要等停止推流指令写出后（最多 350ms）才关闭，等它结束再让对端收到确认
    private func releaseForPeer(_ name: String) async {
        let wasStreaming = model.isConnected && model.videoChat.isActive
        release(requestedBy: name)
        if wasStreaming { try? await Task.sleep(for: .milliseconds(400)) }
    }

    /// 通知在线设备让出后连接眼镜，并恢复后台保活。没有在线设备时立即连接
    func takeOver(target: (id: UUID, name: String)?) async {
        guard !isSwitching, !model.isConnected, !model.isConnecting else { return }
        operationID += 1
        let id = operationID
        isSwitching = true
        defer { if operationID == id { isSwitching = false } }

        clearYielded()
        autoReconnect.resumeByUser()

        // 刚回到前台时 Bonjour 约需 1s 才能发现对端，此时点接管稍等片刻，免得漏掉仍占着眼镜的 Mac
        while peers.isEmpty, ContinuousClock.now - listeningSince < .milliseconds(1200) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if !peers.isEmpty {
            model.appendLog(L("接力：正在通知 \(peerNames) 让出眼镜…", "Handoff: asking \(peerNames) to release the glasses…"))
            let released = await coordinator.requestPeersToRelease()
            model.appendLog(released.isEmpty
                ? L("接力：没有设备确认让出，仍尝试直接连接", "Handoff: no device confirmed the release; connecting anyway")
                : L("接力：\(released.joined(separator: "、")) 已让出眼镜", "Handoff: \(released.joined(separator: ", ")) released the glasses"))
            // 给眼镜一点时间结束旧链路并恢复可连接状态
            try? await Task.sleep(for: .milliseconds(400))
        }
        // 等待期间可能被远端请求让出，此时不再连接
        guard operationID == id else { return }
        autoReconnect.tryConnectNow(model: model, ble: ble, reason: L("接管眼镜", "take over"), preferredTarget: target)
        if ble.bluetoothState != .poweredOn {
            model.appendLog(L("接力：\(ble.bluetoothStateText)，蓝牙就绪后会自动连接", "Handoff: \(ble.bluetoothStateText); will connect once Bluetooth is ready"))
        }
    }

    /// 当检测到 AR1 通道被另一台设备占用且对端在线时，每个连接代次自动触发一次「通知对端让出 + 重连」
    func autoReclaimIfPeerAvailable(target: (id: UUID, name: String)?) {
        guard model.isConnected,
              model.isAr1ChannelSuspectedOccupied,
              !peers.isEmpty,
              !isSwitching,
              lastAutoReclaimedGeneration != model.connectionGeneration else {
            return
        }
        lastAutoReclaimedGeneration = model.connectionGeneration
        model.appendLog(L(
            "接力：检测到 \(peerNames) 在线，自动通知其让出并重新接管完整眼镜通道…",
            "Handoff: detected \(peerNames) online; automatically requesting release and reconnecting…"
        ))
        Task { await reclaimAr1(target: target) }
    }

    /// 主动重新接管完整通道：通知在线对端让出 → 断开当前半残 BLE → 重连
    func reclaimAr1(target: (id: UUID, name: String)?) async {
        guard !isSwitching else { return }
        operationID += 1
        let id = operationID
        isSwitching = true
        defer { if operationID == id { isSwitching = false } }

        clearYielded()
        autoReconnect.resumeByUser()

        if !peers.isEmpty {
            model.appendLog(L("接力：正在通知 \(peerNames) 让出眼镜…", "Handoff: asking \(peerNames) to release the glasses…"))
            let released = await coordinator.requestPeersToRelease()
            model.appendLog(released.isEmpty
                ? L("接力：未收到对端确认，仍断开当前 BLE 重试接管", "Handoff: no peer confirmed; reconnecting anyway")
                : L("接力：\(released.joined(separator: "、")) 已让出眼镜，正在重新连接…", "Handoff: \(released.joined(separator: ", ")) released the glasses; reconnecting…"))
        } else {
            model.appendLog(L("接力：正在断开并重新连接眼镜以重新获取拍照/媒体/AI 通道…", "Handoff: reconnecting to reclaim the glasses AR1 channel…"))
        }

        guard operationID == id else { return }
        model.disconnect()
        try? await Task.sleep(for: .milliseconds(450))
        guard operationID == id, !model.isConnected, !model.isConnecting else { return }
        autoReconnect.tryConnectNow(model: model, ble: ble, reason: L("重新接管眼镜", "reclaim glasses"), preferredTarget: target)
    }

    /// 开始接管，或用户忘记了眼镜
    func clearYielded() {
        hasYielded = false
        yieldedToName = nil
    }
}

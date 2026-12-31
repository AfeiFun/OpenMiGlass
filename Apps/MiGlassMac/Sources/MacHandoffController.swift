import Observation
import SystemConfiguration
import XiaoLinkCore

/// Mac 端接力控制器：App 运行期间持续监听，负责让出眼镜（含系统经典蓝牙链路）与从其他设备接管眼镜
@MainActor
@Observable
final class MacHandoffController {
    /// 眼镜已让出，等待用户手动接管；期间本机不会自动连接
    private(set) var hasYielded = false
    /// 由哪台设备请求让出；手动让出时为 nil
    private(set) var yieldedToName: String?
    /// 让出时系统仍占用经典蓝牙，需要用户手动断开
    private(set) var classicReleaseFailed = false
    /// 正在让出或接管，用于禁用按钮、防止重复触发
    private(set) var isSwitching = false

    private let coordinator: DeviceHandoffCoordinator
    /// 每次让出或接管都会递增；接管等待期间若变化，说明已被新的操作取代
    private var operationID = 0
    /// 已自动尝试过 AR1 重接管的连接代次，避免同一会话反复循环重连
    private var lastAutoReclaimedGeneration: UInt64 = 0

    init() {
        let computerName = SCDynamicStoreCopyComputerName(nil, nil) as String?
        coordinator = DeviceHandoffCoordinator(deviceName: computerName ?? "Mac")
    }

    var peers: [HandoffPeer] { coordinator.discoveredPeers }

    func start(model: GlassesAppModel) {
        coordinator.onLog = { [weak model] in model?.appendLog($0) }
        coordinator.start(
            encryptKeyHexProvider: { [weak model] in model?.encryptKeyHex ?? "" },
            onRemoteRelease: { [weak self, weak model] name in
                guard let self, let model else { return }
                await self.release(model: model, requestedBy: name)
            }
        )
    }

    /// 用户主动让出
    func yield(model: GlassesAppModel) async {
        guard !isSwitching else { return }
        await release(model: model, requestedBy: nil)
    }

    /// 通知在线设备让出后执行 `connect`。没有在线设备时立即连接
    func takeOver(model: GlassesAppModel, connect: @MainActor () -> Void) async {
        guard !isSwitching, !model.isConnected, !model.isConnecting else { return }
        let id = beginOperation()
        defer { endOperation(id) }

        if !peers.isEmpty {
            model.appendLog(L("接力：正在通知 \(peerNames) 让出眼镜…", "Handoff: asking \(peerNames) to release the glasses…"))
            let released = await coordinator.requestPeersToRelease()
            model.appendLog(released.isEmpty
                ? L("接力：没有设备确认让出，仍尝试直接连接", "Handoff: no device confirmed the release; connecting anyway")
                : L("接力：\(released.joined(separator: "、")) 已让出眼镜", "Handoff: \(released.joined(separator: ", ")) released the glasses"))
            // 给眼镜一点时间结束旧链路并恢复可连接状态
            try? await Task.sleep(for: .milliseconds(300))
        }
        // 等待期间可能被远端请求让出，或已由其他入口发起连接
        guard operationID == id, !model.isConnected, !model.isConnecting else { return }
        // 准备主动连接前先停掉让出态守护，避免误踢本次连接
        RFCOMMLink.stopYieldGuard()
        connect()
        if model.isConnecting {
            clearYielded()
        } else if hasYielded {
            RFCOMMLink.startYieldGuard(address: model.selectedAddress, log: { [weak model] msg in model?.appendLog(msg) })
        }
    }

    /// 当检测到 AR1 通道被后台设备占用且对端已回到前台上线时，每个连接代次自动触发一次「通知对端让出 + 重连」
    func autoReclaimIfPeerAvailable(model: GlassesAppModel, connect: @escaping @MainActor () -> Void) {
        guard model.isConnected,
              model.isAr1ChannelSuspectedOccupied,
              !peers.isEmpty,
              !isSwitching,
              lastAutoReclaimedGeneration != model.connectionGeneration else {
            return
        }
        lastAutoReclaimedGeneration = model.connectionGeneration
        model.appendLog(L(
            "接力：检测到 \(peerNames) 已上线，自动通知其让出并重新接管完整眼镜通道…",
            "Handoff: detected \(peerNames) online; automatically requesting release and reconnecting…"
        ))
        Task { await reclaimAr1(model: model, connect: connect) }
    }

    /// 主动重新接管完整通道：先通知在线对端让出，再断开当前仅连小核的 BLE 并重新连接
    func reclaimAr1(model: GlassesAppModel, connect: @escaping @MainActor () -> Void) async {
        guard !isSwitching else { return }
        let id = beginOperation()
        defer { endOperation(id) }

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
        // 给眼镜一点时间清理旧的双 BLE 槽位并恢复单点 AR1 绑定
        try? await Task.sleep(for: .milliseconds(450))
        guard operationID == id, !model.isConnected, !model.isConnecting else { return }
        RFCOMMLink.stopYieldGuard()
        connect()
        if model.isConnecting { clearYielded() }
    }

    /// 眼镜已连上，或用户忘记了眼镜
    func clearYielded() {
        RFCOMMLink.stopYieldGuard()
        hasYielded = false
        yieldedToName = nil
        classicReleaseFailed = false
    }

    var peerNames: String {
        peers.map(\.name).joined(separator: L("、", ", "))
    }

    private func release(model: GlassesAppModel, requestedBy name: String?) async {
        let id = beginOperation()
        defer { endOperation(id) }
        // 先进入已让出态并开启回连守护，再断开，避免断开瞬间或几秒后眼镜自动回连 Mac 抢走声音
        hasYielded = true
        yieldedToName = name
        classicReleaseFailed = false
        RFCOMMLink.startYieldGuard(address: model.selectedAddress, log: { [weak model] msg in model?.appendLog(msg) })
        model.appendLog(name.map { L("接力：\($0) 请求接管眼镜，正在让出…", "Handoff: \($0) is taking over; releasing the glasses…") }
            ?? L("接力：正在让出眼镜…", "Handoff: releasing the glasses…"))

        // 推流中断开时，底层链路要等停止推流指令写出后（最多 350ms）才关闭
        let wasStreaming = model.isConnected && model.videoChat.isActive
        model.disconnect()
        if wasStreaming { try? await Task.sleep(for: .milliseconds(400)) }

        // 对端最多等 1.5s，远端请求缩短轮询，保证能在超时前收到确认
        let released = await RFCOMMLink.releaseClassicLink(
            address: model.selectedAddress,
            maxWaitSeconds: name == nil ? 1.5 : 1.0,
            log: { [weak model] msg in model?.appendLog(msg) }
        )
        guard operationID == id else { return }
        classicReleaseFailed = !released
        model.appendLog(released
            ? L("接力：已让出眼镜，Mac 蓝牙已释放（已开启防回连守护）", "Handoff: glasses released; Mac Bluetooth freed (reconnect guard active)")
            : L("接力：App 已断开，但系统仍占用眼镜的经典蓝牙，请在「系统设置 → 蓝牙」中手动断开", "Handoff: the app disconnected, but macOS still holds the classic Bluetooth link. Disconnect it in System Settings → Bluetooth"))
    }

    private func beginOperation() -> Int {
        operationID += 1
        isSwitching = true
        return operationID
    }

    private func endOperation(_ id: Int) {
        if operationID == id { isSwitching = false }
    }
}

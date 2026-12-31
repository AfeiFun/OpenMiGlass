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

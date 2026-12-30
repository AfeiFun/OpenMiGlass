import Observation
import SwiftUI
import UIKit
import XiaoLinkCore

/// 全局自动无感重连控制器（由进程级 IOSAppRuntime 驱动，完全不依赖 SwiftUI 窗口渲染）：
/// - 前台：启动就绪、切回前台、意外闪断时按短退避自动重连；5 次退避耗尽后自动转为零耗电持久连接等待眼镜唤醒
/// - 后台：未连接或意外断连时向 iOS CoreBluetooth 挂起零耗电持久重连（眼镜唤醒即在后台静默恢复 WearAuthV2 会话）
/// - 手动控制：用户主动点「断开连接」或「忘记」时彻底暂停前后台自动重连
@MainActor
@Observable
final class IOSAutoReconnectController {
    var userPaused: Bool = false
    private(set) var isWaitingRetry: Bool = false
    private var attempt: Int = 0
    private var bgFailAttempt: Int = 0
    private var retryTask: Task<Void, Never>?
    private let backoffSeconds: [Double] = [1.5, 4.0, 8.0, 15.0, 25.0]
    private let bgBackoffSeconds: [Double] = [5.0, 15.0, 30.0, 60.0]

    func pauseByUser(ble: IOSBleManager? = nil) {
        userPaused = true
        bgFailAttempt = 0
        cancelScheduledRetry()
        ble?.disarmBackgroundReconnect(cancelPendingConnection: true)
    }

    func resumeByUser() {
        userPaused = false
        attempt = 0
        bgFailAttempt = 0
        cancelScheduledRetry()
    }

    func cancelScheduledRetry() {
        retryTask?.cancel()
        retryTask = nil
        isWaitingRetry = false
    }

    func onConnected(ble: IOSBleManager) {
        attempt = 0
        bgFailAttempt = 0
        cancelScheduledRetry()
        ble.disarmBackgroundReconnect(cancelPendingConnection: false)
    }

    /// 启动、切回前台或后台持久重连命中时立即连接
    func tryConnectNow(model: GlassesAppModel, ble: IOSBleManager, reason: String, preferredTarget: (id: UUID, name: String)? = nil) {
        guard !userPaused else { return }
        guard ble.bluetoothState == .poweredOn else { return }
        guard model.isValidEncryptKey, !model.isConnected, !model.isConnecting else { return }
        guard let target = preferredTarget ?? resolveSavedTarget(model: model, ble: ble) else { return }
        cancelScheduledRetry()
        model.appendLog(L("自动重连（\(reason)）：\(target.name)", "Auto-reconnect (\(reason)): \(target.name)"))
        let link = ble.makeBluetoothLink(for: target.id, name: target.name)
        model.connect(using: link)
    }

    /// 切入后台、后台断连或前台退避耗尽时立即向 iOS bluetoothd 挂起零耗电持久重连：
    /// 退避延迟通过 CBConnectPeripheralOptionStartDelayKey 交给系统计时，绝不在后台进程内 sleep。
    func armBackgroundIfNeeded(model: GlassesAppModel, ble: IOSBleManager, startDelaySeconds: Int = 0) {
        guard !userPaused else { return }
        guard model.isValidEncryptKey, !model.isConnected, !model.isConnecting else { return }
        guard let target = resolveSavedTarget(model: model, ble: ble) else { return }
        cancelScheduledRetry()
        ble.armBackgroundReconnect(for: target.id, name: target.name, startDelaySeconds: startDelaySeconds)
    }

    /// 蓝牙意外断开或连接失败后，前台按短退避重连，后台或退避耗尽后立即向系统挂起带系统延迟的零耗电持久重连
    func scheduleAfterDrop(model: GlassesAppModel, ble: IOSBleManager, isForeground: Bool, failedDuringHandshake: Bool = false) {
        guard !userPaused else { return }
        guard model.isValidEncryptKey, !model.isConnected, !model.isConnecting else { return }
        if !isForeground {
            let delay: Int
            if failedDuringHandshake || bgFailAttempt > 0 {
                let idx = min(bgFailAttempt, bgBackoffSeconds.count - 1)
                delay = Int(bgBackoffSeconds[idx])
                bgFailAttempt += 1
            } else {
                // 正常已连接后意外断链（如摘下休眠）：立即可挂起零耗电持久等待，仅记一次防连续循环
                delay = 0
                bgFailAttempt = 1
            }
            armBackgroundIfNeeded(model: model, ble: ble, startDelaySeconds: delay)
            return
        }
        guard ble.bluetoothState == .poweredOn else { return }
        guard resolveSavedTarget(model: model, ble: ble) != nil else { return }
        guard attempt < backoffSeconds.count else {
            isWaitingRetry = false
            // 前台退避耗尽后立即向系统挂起带退避延迟的持久连接，避免握手持续失败造成紧密重连循环
            let idx = min(bgFailAttempt, bgBackoffSeconds.count - 1)
            let delay = Int(bgBackoffSeconds[idx])
            bgFailAttempt += 1
            armBackgroundIfNeeded(model: model, ble: ble, startDelaySeconds: delay)
            return
        }

        let delay = backoffSeconds[attempt]
        attempt += 1
        cancelScheduledRetry()
        isWaitingRetry = true
        model.appendLog(L("将于 \(String(format: "%.1f", delay)) 秒后自动重连（第 \(attempt) 次）…", "Auto-reconnecting in \(String(format: "%.1f", delay))s (attempt \(attempt))…"))

        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.isWaitingRetry = false
            let fg = UIApplication.shared.applicationState != .background
            if fg {
                self.tryConnectNow(model: model, ble: ble, reason: L("断连自动恢复", "auto-recovery"))
            } else {
                self.armBackgroundIfNeeded(model: model, ble: ble)
            }
        }
    }

    /// 仅认已保存的眼镜 UUID，绝不自动盲连其他未配对设备（避免「忘记」重启后被误连回）
    private func resolveSavedTarget(model: GlassesAppModel, ble: IOSBleManager) -> (id: UUID, name: String)? {
        guard let saved = UUID(uuidString: model.blePeripheralId) else { return nil }
        let name = ble.discoveredDevices.first(where: { $0.id == saved })?.name
            ?? ble.retrievePeripheralName(id: saved)
            ?? "Xiaomi AI Glasses"
        return (saved, name)
    }
}

/// 进程级运行容器：由 UIApplicationDelegate.didFinishLaunchingWithOptions 同步唤醒，
/// 所有蓝牙状态恢复、后台断连重挂、前后台切换逻辑均在此闭环，完全不依赖 SwiftUI WindowGroup 是否渲染。
@MainActor
final class IOSAppRuntime {
    static let shared = IOSAppRuntime()

    let model: GlassesAppModel
    let ble: IOSBleManager
    let autoReconnect: IOSAutoReconnectController
    let handoff: IOSHandoffController

    private var lifecycleObservers: [NSObjectProtocol] = []

    private static var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    private static var logFileURL: URL {
        documentsDir.appendingPathComponent("miglass_latest.log")
    }

    private static var previousLogFileURL: URL {
        documentsDir.appendingPathComponent("miglass_previous.log")
    }

    private var isForeground: Bool {
        UIApplication.shared.applicationState != .background
    }

    private init() {
        let model = GlassesAppModel(phoneModel: "iPhone")
        let ble = IOSBleManager(restoreIdentifier: "org.openmiglass.ble.central")
        let autoReconnect = IOSAutoReconnectController()
        self.model = model
        self.ble = ble
        self.autoReconnect = autoReconnect
        self.handoff = IOSHandoffController(model: model, ble: ble, autoReconnect: autoReconnect)

        // 保留上一份日志以便复盘后台唤醒现场
        let url = Self.logFileURL
        let prevUrl = Self.previousLogFileURL
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: prevUrl)
            try? FileManager.default.moveItem(at: url, to: prevUrl)
        }
        try? "--- MiGlassIOS session started \(Date()) ---\n".write(to: url, atomically: true, encoding: .utf8)

        model.onLogAppended = { line in
            let data = Data((line + "\n").utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
        ble.onDebugLog = { line in
            model.appendLog("[BLE] \(line)")
        }

        // 脱离 WindowGroup：进程级监听连接状态变更（纯后台唤醒后再断连也能立刻重挂持久连接）
        model.onConnectionStateChanged = { [weak self] oldState, newState in
            guard let self else { return }
            switch newState {
            case .ready:
                self.autoReconnect.onConnected(ble: self.ble)
            case .closed, .failed:
                if oldState == .ready || oldState == .negotiating || oldState == .authenticating {
                    let handshakeFailed = (newState == .failed) || oldState == .negotiating || oldState == .authenticating
                    self.autoReconnect.scheduleAfterDrop(
                        model: self.model,
                        ble: self.ble,
                        isForeground: self.isForeground,
                        failedDuringHandshake: handshakeFailed
                    )
                }
            default:
                break
            }
        }

        // 脱离 WindowGroup：蓝牙状态变更回调
        ble.onBluetoothStateChanged = { [weak self] state in
            guard let self, state == .poweredOn else { return }
            if self.isForeground {
                self.autoReconnect.tryConnectNow(model: self.model, ble: self.ble, reason: L("蓝牙就绪", "bluetooth ready"))
            } else {
                self.autoReconnect.armBackgroundIfNeeded(model: self.model, ble: self.ble)
            }
        }

        ble.onBackgroundPeripheralReady = { [weak self] id, name in
            guard let self else { return }
            // 严格核对已保存的 UUID，避免「忘记眼镜」后由系统状态恢复旁路重新连回旧外设；
            // 仅精准断开并清理该旧外设，不误取消可能已挂起的新眼镜重连
            guard id.uuidString.caseInsensitiveCompare(self.model.blePeripheralId) == .orderedSame else {
                self.model.appendLog(L("忽略非当前配对设备的后台状态恢复：\(name)", "Ignored background restore for unsaved peripheral: \(name)"))
                self.ble.cancelPeripheralConnection(id: id)
                return
            }
            self.autoReconnect.tryConnectNow(
                model: self.model,
                ble: self.ble,
                reason: L("后台唤醒恢复", "background restore"),
                preferredTarget: (id, name)
            )
        }

        // 进程级监听 UIApplication 前后台通知
        let nc = NotificationCenter.default
        let activeObs = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 通知派发与执行之间可能已退到后台，不在后台开启监听
                if self.isForeground { self.handoff.start() }
                self.autoReconnect.cancelScheduledRetry()
                // 保持后台挂起标记直到 openLink 真正接管（避免 300ms 窗口内 didConnect 到达被误断开）
                if !self.autoReconnect.userPaused && !self.model.isConnected && !self.model.isConnecting {
                    self.autoReconnect.resumeByUser()
                    try? await Task.sleep(for: .milliseconds(300))
                    guard self.isForeground else { return }
                    self.autoReconnect.tryConnectNow(model: self.model, ble: self.ble, reason: L("返回前台", "foreground"))
                }
            }
        }
        let bgObs = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handoff.stop()
                // 进后台停止不指定服务的广域扫描以省电；保持已有连接，未连接时挂起零耗电持久重连
                if self.ble.isScanning {
                    self.ble.stopScan()
                }
                self.autoReconnect.cancelScheduledRetry()
                self.autoReconnect.armBackgroundIfNeeded(model: self.model, ble: self.ble)
            }
        }
        lifecycleObservers = [activeObs, bgObs]

        model.refreshLocalMedia()
    }
}

final class MiGlassAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 同步唤醒进程级单实例，确保 iOS 后台蓝牙状态恢复时立刻创建 CBCentralManager 并挂载回调
        _ = IOSAppRuntime.shared
        return true
    }
}

@main
struct MiGlassIOSApp: App {
    @UIApplicationDelegateAdaptor(MiGlassAppDelegate.self) private var appDelegate
    @State private var selectedTab = 0

    private var runtime: IOSAppRuntime { IOSAppRuntime.shared }
    private var model: GlassesAppModel { runtime.model }
    private var ble: IOSBleManager { runtime.ble }
    private var autoReconnect: IOSAutoReconnectController { runtime.autoReconnect }
    private var handoff: IOSHandoffController { runtime.handoff }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selectedTab) {
                IOSDeviceView(model: model, ble: ble, autoReconnect: autoReconnect, handoff: handoff)
                    .tabItem { Label(L("设备", "Device"), systemImage: "eyeglasses") }
                    .tag(0)

                IOSGalleryView(model: model)
                    .tabItem { Label(L("相册", "Gallery"), systemImage: "photo.on.rectangle.angled") }
                    .tag(1)

                IOSVideoChatView(model: model)
                    .tabItem { Label(L("视频对话", "Video Chat"), systemImage: "video.fill") }
                    .tag(2)

                IOSAssistantView(model: model)
                    .tabItem { Label("Gemini", systemImage: "sparkles") }
                    .tag(3)

                IOSMoreView(model: model, ble: ble)
                    .tabItem { Label(L("更多", "More"), systemImage: "ellipsis.circle") }
                    .tag(4)
            }
            .id(model.appLanguage)
            .onAppear {
                if ble.bluetoothState == .poweredOn {
                    autoReconnect.tryConnectNow(model: model, ble: ble, reason: L("启动", "launch"))
                }
            }
            .onChange(of: ble.discoveredDevices.count) { _, _ in
                if autoReconnect.isWaitingRetry && UIApplication.shared.applicationState != .background {
                    autoReconnect.tryConnectNow(model: model, ble: ble, reason: L("发现眼镜", "glasses discovered"))
                }
            }
        }
    }
}

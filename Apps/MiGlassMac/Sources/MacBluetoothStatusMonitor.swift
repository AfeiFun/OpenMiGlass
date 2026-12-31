import AppKit
import CoreAudio
import Foundation
import IOBluetooth
import Observation
import XiaoLinkCore

/// 实时监听 Mac 端眼镜「传统蓝牙（音频 A2DP）」连接状态与系统默认音频输出路由
@MainActor
@Observable
final class MacBluetoothStatusMonitor {
    /// 眼镜的传统音频蓝牙（A2DP）是否已真正上线（以 CoreAudio 中存在眼镜输出设备为准，排除仅有 BLE GATT ACL 的假连接）
    private(set) var isClassicAudioConnected: Bool = false
    /// 系统 IOBluetooth 基带是否仍处于连接态（包含 A2DP 或残留 ACL/HFP）
    private(set) var isBasebandConnected: Bool = false
    /// Mac 当前系统默认音频输出是否指向眼镜
    private(set) var isAudioOutputOnGlasses: Bool = false
    /// 当前系统默认输出设备名称
    private(set) var currentOutputName: String = ""
    /// 正在主动连接或断开传统蓝牙
    var isUpdatingClassicAudio: Bool = false
    /// 最近一次音频/传统蓝牙按钮操作的即时反馈
    var actionFeedback: String = ""
    var actionFeedbackIsError: Bool = false

    @ObservationIgnored nonisolated(unsafe) private var targetAddress: String?
    @ObservationIgnored nonisolated(unsafe) private var connectNotif: IOBluetoothUserNotification?
    @ObservationIgnored nonisolated(unsafe) private var disconnectNotifs: [IOBluetoothUserNotification] = []
    @ObservationIgnored nonisolated(unsafe) private var audioOutputListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored nonisolated(unsafe) private var audioDevicesListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored nonisolated(unsafe) private var appActiveObserver: NSObjectProtocol?
    @ObservationIgnored private var bridge: NotificationBridge?

    init() {
        let bridge = NotificationBridge { [weak self] in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        self.bridge = bridge

        connectNotif = IOBluetoothDevice.register(
            forConnectNotifications: bridge,
            selector: #selector(NotificationBridge.handleBluetoothEvent(_:device:))
        )

        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }

        installAudioListeners()
        refresh()
    }

    deinit {
        connectNotif?.unregister()
        for n in disconnectNotifs { n.unregister() }
        if let appActiveObserver {
            NotificationCenter.default.removeObserver(appActiveObserver)
        }
        if let block = audioOutputListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                block
            )
        }
        if let block = audioDevicesListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                block
            )
        }
    }

    func updateTargetAddress(_ address: String) {
        let cleaned = address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":")
            .uppercased()
        let next = cleaned.isEmpty ? nil : cleaned
        if targetAddress != next {
            targetAddress = next
            refresh()
        }
    }

    func refresh() {
        let matched = matchedGlassesDevices()
        let connectedDevices = matched.filter { $0.isConnected() }
        isBasebandConnected = !connectedDevices.isEmpty
        isClassicAudioConnected = MacAudioRoute.hasGlassesAudioDevice()
        isAudioOutputOnGlasses = MacAudioRoute.isDefaultOutputOnGlasses()
        currentOutputName = MacAudioRoute.currentDefaultOutputName()
        if isClassicAudioConnected && isAudioOutputOnGlasses {
            actionFeedback = ""
            actionFeedbackIsError = false
        }

        // 为当前已连接的眼镜实例挂载断连监听，断开时立即刷新状态
        for n in disconnectNotifs { n.unregister() }
        disconnectNotifs.removeAll()
        if let bridge {
            for dev in connectedDevices {
                if let notif = dev.register(
                    forDisconnectNotification: bridge,
                    selector: #selector(NotificationBridge.handleBluetoothEvent(_:device:))
                ) {
                    disconnectNotifs.append(notif)
                }
            }
        }
    }

    private func matchedGlassesDevices() -> [IOBluetoothDevice] {
        let rawList = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        var result: [IOBluetoothDevice] = []
        var seen = Set<ObjectIdentifier>()

        func add(_ dev: IOBluetoothDevice) {
            if seen.insert(ObjectIdentifier(dev)).inserted {
                result.append(dev)
            }
        }

        if let target = targetAddress {
            for dev in rawList {
                let addr = dev.addressString?.replacingOccurrences(of: "-", with: ":").uppercased()
                if addr == target { add(dev) }
            }
            if let direct = IOBluetoothDevice(addressString: target.replacingOccurrences(of: ":", with: "-")) {
                add(direct)
            }
        }

        for dev in rawList {
            if let name = dev.name, MacAudioRoute.isLikelyGlassesName(name) {
                add(dev)
            }
        }

        return result
    }

    private func installAudioListeners() {
        var outAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let outBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &outAddr,
            DispatchQueue.main,
            outBlock
        ) == noErr {
            audioOutputListener = outBlock
        }

        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devAddr,
            DispatchQueue.main,
            devBlock
        ) == noErr {
            audioDevicesListener = devBlock
        }
    }
}

private final class NotificationBridge: NSObject {
    private let onEvent: @Sendable () -> Void

    init(onEvent: @escaping @Sendable () -> Void) {
        self.onEvent = onEvent
    }

    @objc func handleBluetoothEvent(_ notification: IOBluetoothUserNotification?, device: IOBluetoothDevice?) {
        _ = notification
        _ = device
        onEvent()
    }
}

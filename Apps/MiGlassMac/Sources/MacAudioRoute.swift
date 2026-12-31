import CoreAudio
import Foundation
import XiaoLinkCore

/// macOS 系统默认音频路由工具：在让出眼镜时自动将 Mac 默认输出/输入切离眼镜，
/// 避免 Mac 声音继续从眼镜发出，同时释放 coreaudiod 对眼镜 A2DP/HFP 链路的占用。
enum MacAudioRoute {
    static func isLikelyGlassesName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("glass") || lower.contains("眼镜") || lower.contains("o95") || lower.contains("662d")
    }

    static func isDefaultOutputOnGlasses() -> Bool {
        if let id = defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice),
           let name = deviceName(id),
           isLikelyGlassesName(name) {
            return true
        }
        if let id = defaultDeviceID(selector: kAudioHardwarePropertyDefaultSystemOutputDevice),
           let name = deviceName(id),
           isLikelyGlassesName(name) {
            return true
        }
        return false
    }

    static func currentDefaultOutputName() -> String {
        if let id = defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice),
           let name = deviceName(id),
           !name.isEmpty {
            return name
        }
        return L("系统默认", "System Default")
    }

    /// CoreAudio 中是否存在可用的小米眼镜音频输出设备（真正建立了 A2DP/音频通道，排除仅有 BLE GATT ACL 的假连接）
    static func hasGlassesAudioDevice() -> Bool {
        for id in allAudioDeviceIDs() {
            if hasChannels(id, isInput: false),
               let name = deviceName(id),
               isLikelyGlassesName(name) {
                return true
            }
        }
        return false
    }

    /// 当眼镜传统蓝牙音频设备已在 CoreAudio 中出现时，将 Mac 默认输出与系统提示音切换到眼镜
    @discardableResult
    static func switchToGlassesIfAvailable() -> String? {
        let allDevices = allAudioDeviceIDs()
        for id in allDevices {
            guard hasChannels(id, isInput: false),
                  let name = deviceName(id),
                  isLikelyGlassesName(name) else {
                continue
            }
            let okOut = setDefaultDevice(id, selector: kAudioHardwarePropertyDefaultOutputDevice)
            _ = setDefaultDevice(id, selector: kAudioHardwarePropertyDefaultSystemOutputDevice)
            if okOut {
                return name
            }
        }
        return nil
    }

    /// 若系统默认输出、默认提示音输出或默认输入指向小米眼镜，切回本机非眼镜设备（优先内置扬声器/麦克风）。
    /// 返回本次实际切换的说明列表（空数组表示当前默认音频未指向眼镜）。
    @discardableResult
    static func switchAwayFromGlassesIfNeeded() -> [String] {
        var logs: [String] = []
        let allDevices = allAudioDeviceIDs()

        let outputTargets: [(AudioObjectPropertySelector, String)] = [
            (kAudioHardwarePropertyDefaultOutputDevice, L("默认输出", "Default Output")),
            (kAudioHardwarePropertyDefaultSystemOutputDevice, L("系统提示音", "System Alert Output")),
        ]
        for (selector, label) in outputTargets {
            guard let curId = defaultDeviceID(selector: selector),
                  let curName = deviceName(curId),
                  isLikelyGlassesName(curName) else {
                continue
            }
            if let fallback = bestFallbackDevice(from: allDevices, isInput: false),
               setDefaultDevice(fallback.id, selector: selector) {
                logs.append(L(
                    "已将 Mac \(label)从「\(curName)」切至「\(fallback.name)」",
                    "Switched Mac \(label) from \"\(curName)\" to \"\(fallback.name)\""
                ))
            }
        }

        if let curIn = defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice),
           let curInName = deviceName(curIn),
           isLikelyGlassesName(curInName),
           let fallbackIn = bestFallbackDevice(from: allDevices, isInput: true),
           setDefaultDevice(fallbackIn.id, selector: kAudioHardwarePropertyDefaultInputDevice) {
            logs.append(L(
                "已将 Mac 默认输入从「\(curInName)」切至「\(fallbackIn.name)」",
                "Switched Mac Default Input from \"\(curInName)\" to \"\(fallbackIn.name)\""
            ))
        }

        return logs
    }

    // MARK: - 默认输出变更守护（让出眼镜期间若系统自动把音频切回眼镜，立刻切离）

    @MainActor
    private static var outputListenerBlock: AudioObjectPropertyListenerBlock?

    @MainActor
    static func startOutputGuard(onSwitchedAway: @escaping @MainActor ([String]) -> Void) {
        stopOutputGuard()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor in
                guard outputListenerBlock != nil else { return }
                let notes = switchAwayFromGlassesIfNeeded()
                if !notes.isEmpty {
                    onSwitchedAway(notes)
                }
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            outputListenerBlock = block
        }
    }

    @MainActor
    static func stopOutputGuard() {
        guard let block = outputListenerBlock else { return }
        outputListenerBlock = nil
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

    // MARK: - CoreAudio Helpers

    private static func allAudioDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    private static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else {
            return nil
        }
        return deviceID
    }

    private static func setDefaultDevice(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableID = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &mutableID) == noErr
    }

    private static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfName) == noErr,
              let name = cfName?.takeRetainedValue() as String? else {
            return nil
        }
        return name
    }

    private static func transportType(_ deviceID: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return 0
        }
        return transport
    }

    private static func hasChannels(_ deviceID: AudioDeviceID, isInput: Bool) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: isInput ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return false
        }
        let listPtr = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return listPtr.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func bestFallbackDevice(from ids: [AudioDeviceID], isInput: Bool) -> (id: AudioDeviceID, name: String)? {
        var candidates: [(id: AudioDeviceID, name: String, score: Int)] = []
        for id in ids {
            guard hasChannels(id, isInput: isInput),
                  let name = deviceName(id),
                  !name.isEmpty,
                  !isLikelyGlassesName(name) else {
                continue
            }
            let transport = transportType(id)
            let score: Int
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn: score = 100
            case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeUSB: score = 60
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: score = 10
            default: score = 40
            }
            candidates.append((id, name, score))
        }
        guard let best = candidates.max(by: { $0.score < $1.score }) else { return nil }
        return (best.id, best.name)
    }
}

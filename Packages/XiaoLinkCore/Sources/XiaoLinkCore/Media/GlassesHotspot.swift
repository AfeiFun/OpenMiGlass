import Foundation
#if os(macOS)
import CoreWLAN
#endif
#if os(iOS)
import NetworkExtension
#endif

/// 眼镜自建热点（System 88 应答）的连接信息；密码仅驻留内存，不写日志、不落盘
public struct GlassesHotspot: Equatable, Sendable {
    public let ssid: String
    public let password: String
    public let gateway: String

    public init(ssid: String, password: String, gateway: String) {
        self.ssid = ssid
        self.password = password
        self.gateway = gateway
    }
}

/// 让本机临时加入 / 离开眼镜热点。离开时必须尽力恢复用户原来的网络
public protocol HotspotConnector: Sendable {
    func join(_ hotspot: GlassesHotspot) async throws
    /// 返回 false 表示原网络未能自动恢复，需要用户手动重连
    func leave(_ hotspot: GlassesHotspot) async -> Bool
}

public enum HotspotError: Swift.Error, LocalizedError {
    case noWifiInterface
    case notFound(ssid: String)
    case joinFailed(ssid: String, reason: String)
    case noAddress(ssid: String)

    public var errorDescription: String? {
        switch self {
        case .noWifiInterface:
            return L("本机没有可用的 Wi-Fi 网卡，无法加入眼镜热点", "No Wi-Fi interface available to join the glasses hotspot")
        case .notFound(let ssid):
            return L("没有搜到眼镜热点「\(ssid)」，请把眼镜靠近本机后重试", "Glasses hotspot \"\(ssid)\" not found. Move the glasses closer and retry")
        case .joinFailed(let ssid, let reason):
            return L("加入眼镜热点「\(ssid)」失败：\(reason)", "Failed to join glasses hotspot \"\(ssid)\": \(reason)")
        case .noAddress(let ssid):
            return L("已加入眼镜热点「\(ssid)」，但没有分配到 IP 地址", "Joined \"\(ssid)\" but no IP address was assigned")
        }
    }
}

extension NetworkAddresses {
    /// 两个 IPv4 是否处于同一 /24（眼镜热点固定为 192.168.43.0/24）
    static func sameSubnet24(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: "."), y = b.split(separator: ".")
        return x.count == 4 && y.count == 4 && x.prefix(3).elementsEqual(y.prefix(3))
    }

    static func hasAddress(inSubnetOf gateway: String) -> Bool {
        localIPv4Addresses().contains { sameSubnet24($0.ip, gateway) }
    }

    static func waitForAddress(inSubnetOf gateway: String, seconds: Int) async throws -> Bool {
        for _ in 0..<(seconds * 2) {
            if hasAddress(inSubnetOf: gateway) { return true }
            try await Task.sleep(for: .milliseconds(500))
        }
        return false
    }
}

#if os(macOS)
/// macOS：CoreWLAN 定向扫描确认热点已出现，再用系统自带的 networksetup 加入。
/// 不能用 CWInterface.associate：App 没有定位权限时扫描结果的 SSID 会被系统抹成 nil，关联必定失败（-3900 / tmpErr）
public final class SystemHotspotConnector: HotspotConnector, @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.openmiglass.hotspot")
    /// 仅在 queue 上读写
    private var previous: (powerOn: Bool, associated: Bool, remembered: Bool)?

    public init() {}

    public func join(_ hotspot: GlassesHotspot) async throws {
        let ssid = hotspot.ssid
        try await onQueue {
            let iface = try Self.interface()
            let powerOn = iface.powerOn()
            let online = NetworkAddresses.localIPv4Addresses().contains { $0.interface == iface.interfaceName }
            let remembered = Self.isRemembered(ssid, on: iface.interfaceName ?? "en0")
            self.previous = (powerOn, online, remembered)
            if !powerOn { try iface.setPower(true) }
        }

        var lastError: Swift.Error = HotspotError.notFound(ssid: ssid)
        var joined = false
        for attempt in 0..<6 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            do {
                try await onQueue {
                    let iface = try Self.interface()
                    guard try !iface.scanForNetworks(withSSID: Data(ssid.utf8)).isEmpty else {
                        throw HotspotError.notFound(ssid: ssid)
                    }
                    var args = ["-setairportnetwork", iface.interfaceName ?? "en0", ssid]
                    if !hotspot.password.isEmpty { args.append(hotspot.password) }
                    // networksetup 失败时退出码仍是 0，只能靠有没有输出判断
                    let output = try Self.networksetup(args)
                    guard output.isEmpty else {
                        throw HotspotError.joinFailed(ssid: ssid, reason: output)
                    }
                }
                joined = true
                break
            } catch {
                lastError = error
            }
        }
        guard joined else { throw lastError }
        guard try await NetworkAddresses.waitForAddress(inSubnetOf: hotspot.gateway, seconds: 15) else {
            throw HotspotError.noAddress(ssid: ssid)
        }
    }

    public func leave(_ hotspot: GlassesHotspot) async -> Bool {
        let before = try? await onQueue { () -> (powerOn: Bool, associated: Bool, remembered: Bool)? in
            defer { self.previous = nil }
            guard let before = self.previous else { return nil }
            let iface = try Self.interface()
            // networksetup 会把热点记进已知网络，用完删掉，避免以后自动连上眼镜而断网
            if !before.remembered {
                _ = try? Self.networksetup(["-removepreferredwirelessnetwork", iface.interfaceName ?? "en0", hotspot.ssid])
            }
            if NetworkAddresses.hasAddress(inSubnetOf: hotspot.gateway) { iface.disassociate() }
            if !before.powerOn { try iface.setPower(false) }
            return before
        }
        guard let before = before ?? nil, before.powerOn, before.associated else { return true }

        if await waitForOriginalNetwork(hotspot, seconds: 5) { return true }
        // disassociate 后系统不一定会立刻自动加入已知网络，重启一次 Wi-Fi 电源必定触发
        try? await onQueue { try Self.interface().setPower(false) }
        try? await Task.sleep(for: .seconds(1))
        try? await onQueue { try Self.interface().setPower(true) }
        return await waitForOriginalNetwork(hotspot, seconds: 20)
    }

    private func waitForOriginalNetwork(_ hotspot: GlassesHotspot, seconds: Int) async -> Bool {
        let name = try? await onQueue { try Self.interface().interfaceName }
        for _ in 0..<(seconds * 2) {
            if NetworkAddresses.localIPv4Addresses().contains(where: {
                $0.interface == name && !NetworkAddresses.sameSubnet24($0.ip, hotspot.gateway)
            }) { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    private static func interface() throws -> CWInterface {
        guard let iface = CWWiFiClient.shared().interface() else { throw HotspotError.noWifiInterface }
        return iface
    }

    private static func isRemembered(_ ssid: String, on interface: String) -> Bool {
        let list = (try? networksetup(["-listpreferredwirelessnetworks", interface])) ?? ""
        return list.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == ssid }
    }

    /// 返回去掉首尾空白的输出；超过 30 秒强制结束
    private static func networksetup(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let watchdog = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: watchdog)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationReason == .exit else { throw URLError(.timedOut) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// CoreWLAN 的扫描与 networksetup 都是同步阻塞调用，统一放到后台串行队列
    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result(catching: work)) }
        }
    }
}
#else
/// iOS：NEHotspotConfiguration（首次会弹系统「加入 Wi-Fi」确认框；需要 Hotspot Configuration 权限）
public final class SystemHotspotConnector: HotspotConnector {
    public init() {}

    public func join(_ hotspot: GlassesHotspot) async throws {
        let config = hotspot.password.isEmpty
            ? NEHotspotConfiguration(ssid: hotspot.ssid)
            : NEHotspotConfiguration(ssid: hotspot.ssid, passphrase: hotspot.password, isWEP: false)
        // 仅本次有效：App 退出后系统自动断开，不会残留到已知网络
        config.joinOnce = true
        do {
            try await NEHotspotConfigurationManager.shared.apply(config)
        } catch {
            let ns = error as NSError
            let code = ns.domain == NEHotspotConfigurationErrorDomain ? NEHotspotConfigurationError(rawValue: ns.code) : nil
            switch code {
            case .alreadyAssociated:
                break
            case .userDenied:
                throw CancellationError()
            default:
                throw HotspotError.joinFailed(ssid: hotspot.ssid, reason: error.localizedDescription)
            }
        }
        // apply 成功只代表配置被接受，拿到热点网段地址才算真正连上
        guard try await NetworkAddresses.waitForAddress(inSubnetOf: hotspot.gateway, seconds: 20) else {
            throw HotspotError.noAddress(ssid: hotspot.ssid)
        }
        // iOS 刚切到无外网热点时网络路由会有短暂抖动，稍等 400ms 再发起 HTTP 同步
        try await Task.sleep(for: .milliseconds(400))
    }

    public func leave(_ hotspot: GlassesHotspot) async -> Bool {
        // 移除配置后 iOS 会自动回到原来的 Wi-Fi
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: hotspot.ssid)
        return true
    }
}
#endif

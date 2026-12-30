import Darwin
import Foundation

/// 枚举本机可被眼镜访问的局域网 / 个人热点 IPv4 地址（Wi-Fi en0 与 iOS 热点 bridge100 优先）
public enum NetworkAddresses {
    public struct InterfaceAddress: Identifiable, Equatable, Sendable {
        public let interface: String
        public let ip: String
        public var id: String { "\(interface):\(ip)" }
        public var isHotspot: Bool { interface.hasPrefix("bridge") }
        public var label: String {
            if interface == "en0" { return "\(ip) · Wi-Fi" }
            if isHotspot { return "\(ip) · \(L("个人热点", "Hotspot"))" }
            return "\(ip) · \(interface)"
        }
    }

    public static func localIPv4Addresses() -> [InterfaceAddress] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(addrs) }

        var results: [InterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let up = (flags & IFF_UP) != 0
            let loopback = (flags & IFF_LOOPBACK) != 0
            if up, !loopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                // 仅保留局域网/Wi-Fi (en*) 与个人热点 (bridge*)，排除蜂窝 pdp_ip* 与 VPN utun*
                guard name.hasPrefix("en") || name.hasPrefix("bridge") else {
                    cursor = current.pointee.ifa_next
                    continue
                }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if isPrivateIPv4(ip) {
                        results.append(InterfaceAddress(interface: name, ip: ip))
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }

        return results.sorted { a, b in
            priority(a.interface) < priority(b.interface)
        }
    }

    private static func priority(_ name: String) -> Int {
        if name == "en0" { return 0 }
        if name.hasPrefix("bridge") { return 1 }
        if name.hasPrefix("en") { return 2 }
        return 3
    }

    private static func isPrivateIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        return false
    }
}

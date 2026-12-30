import Foundation

/// AMF0 编解码子集（用于 RTMP 命令与元数据，含递归深度与容量上限防护，防止畸形包打崩 App）
public enum Amf0 {
    private static let maxDepth = 16
    private static let maxArrayCount = 65_536

    private final class StopToken {}
    private final class EndToken {}
    private static let stopToken = StopToken()
    private static let endToken = EndToken()

    public static func decode(_ data: Data, offset: Int = 0) -> [Any?] {
        guard offset >= 0, offset <= data.count else { return [] }
        let bytes = [UInt8](data)
        var pos = offset
        var out: [Any?] = []
        while pos < bytes.count {
            guard let v = readValue(bytes, pos: &pos, depth: 0) else { break }
            if v is StopToken || v is EndToken { break }
            out.append(v is NSNull ? nil : v)
        }
        return out
    }

    private static func readU16(_ b: [UInt8], pos: inout Int) -> Int? {
        guard pos + 2 <= b.count else { return nil }
        let v = (Int(b[pos]) << 8) | Int(b[pos + 1])
        pos += 2
        return v
    }

    private static func readU32(_ b: [UInt8], pos: inout Int) -> Int? {
        guard pos + 4 <= b.count else { return nil }
        let v = (Int(b[pos]) << 24) | (Int(b[pos + 1]) << 16) | (Int(b[pos + 2]) << 8) | Int(b[pos + 3])
        pos += 4
        return v
    }

    private static func readDouble(_ b: [UInt8], pos: inout Int) -> Double? {
        guard pos + 8 <= b.count else { return nil }
        var bits: UInt64 = 0
        for i in 0..<8 {
            bits = (bits << 8) | UInt64(b[pos + i])
        }
        pos += 8
        return Double(bitPattern: bits)
    }

    private static func readString(_ b: [UInt8], length: Int, pos: inout Int) -> String? {
        guard length >= 0, pos + length <= b.count else { return nil }
        let s = String(bytes: b[pos..<(pos + length)], encoding: .utf8) ?? ""
        pos += length
        return s
    }

    private static func readProperties(_ b: [UInt8], pos: inout Int, depth: Int) -> [String: Any?]? {
        guard depth < maxDepth else { return nil }
        var map: [String: Any?] = [:]
        while pos < b.count {
            guard let len = readU16(b, pos: &pos),
                  let key = readString(b, length: len, pos: &pos),
                  let val = readValue(b, pos: &pos, depth: depth + 1) else { return nil }
            if val is EndToken || val is StopToken { break }
            let resolved: Any? = (val is NSNull) ? nil : val
            map[key] = resolved
        }
        return map
    }

    private static func readValue(_ b: [UInt8], pos: inout Int, depth: Int) -> Any? {
        guard depth < maxDepth, pos < b.count else { return nil }
        let marker = b[pos]
        pos += 1
        switch marker {
        case 0:
            return readDouble(b, pos: &pos)
        case 1:
            guard pos < b.count else { return nil }
            let flag = b[pos] != 0
            pos += 1
            return flag
        case 2:
            guard let len = readU16(b, pos: &pos) else { return nil }
            return readString(b, length: len, pos: &pos)
        case 3:
            return readProperties(b, pos: &pos, depth: depth)
        case 5, 6:
            return NSNull()
        case 8:
            guard readU32(b, pos: &pos) != nil else { return nil }
            return readProperties(b, pos: &pos, depth: depth)
        case 9:
            return endToken
        case 10:
            guard let count = readU32(b, pos: &pos), (0...maxArrayCount).contains(count) else { return nil }
            var list: [Any?] = []
            list.reserveCapacity(min(count, max(0, b.count - pos)))
            for _ in 0..<count {
                guard let item = readValue(b, pos: &pos, depth: depth + 1) else { return nil }
                let resolved: Any? = (item is NSNull) ? nil : item
                list.append(resolved)
            }
            return list
        case 11:
            guard readDouble(b, pos: &pos) != nil, readU16(b, pos: &pos) != nil else { return nil }
            return NSNull()
        case 12:
            guard let len = readU32(b, pos: &pos) else { return nil }
            return readString(b, length: len, pos: &pos)
        default:
            return stopToken
        }
    }

    public static func encode(_ values: [Any?]) -> Data {
        var out = Data()
        for v in values {
            write(v, to: &out)
        }
        return out
    }

    private static func write(_ value: Any?, to out: inout Data) {
        if value == nil || value is NSNull {
            out.append(5)
            return
        }
        switch value {
        case let b as Bool:
            out.append(1)
            out.append(b ? 1 : 0)
        case let i as Int:
            writeDouble(Double(i), to: &out)
        case let d as Double:
            writeDouble(d, to: &out)
        case let s as String:
            out.append(2)
            writeKey(s, to: &out)
        case let dict as [String: Any?]:
            out.append(3)
            for k in dict.keys.sorted() {
                writeKey(k, to: &out)
                write(dict[k] ?? nil, to: &out)
            }
            out.append(contentsOf: [0, 0, 9])
        default:
            out.append(5)
        }
    }

    private static func writeDouble(_ v: Double, to out: inout Data) {
        out.append(0)
        var bits = v.bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
    }

    private static func writeKey(_ s: String, to out: inout Data) {
        let bytes = Data(s.utf8)
        out.append(UInt8((bytes.count >> 8) & 0xFF))
        out.append(UInt8(bytes.count & 0xFF))
        out.append(bytes)
    }
}

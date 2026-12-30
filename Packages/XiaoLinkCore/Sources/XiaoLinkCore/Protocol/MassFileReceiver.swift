import Foundation

/// L2 channel 2（Mass 通道）蓝牙缩略图分片重组与 CRC32 校验（对齐 Android xiaolink MassFileReceiver.kt）
public final class MassFileReceiver {
    public struct File: Equatable, Sendable {
        public let id: String
        public let flag: Int
        public let content: Data
        public let crcOk: Bool
    }

    public static let thumbnailCmd: UInt8 = 131

    private var slices: [Int: Data] = [:]
    private var total: Int = 0

    public init() {}

    public var progress: (received: Int, total: Int) {
        (slices.count, total)
    }

    /// 喂入一包 L2 channel 2 数据；集齐全部有效分片时返回重组结果，否则返回 nil
    public func feed(_ data: Data) -> File? {
        guard data.count > 6 else { return nil }
        let b = [UInt8](data)
        guard b[1] == Self.thumbnailCmd else { return nil }
        let count = Int(b[2]) | (Int(b[3]) << 8)
        let index = Int(b[4]) | (Int(b[5]) << 8)
        guard count > 0, index >= 1, index <= count else { return nil }

        if index == 1 {
            slices.removeAll(keepingCapacity: true)
            total = count
        } else if slices.isEmpty || count != total {
            return nil
        }

        slices[index] = Data(b[6...])
        guard total > 0, slices.count == total else { return nil }

        var joined = Data()
        for i in 1...total {
            guard let chunk = slices[i] else {
                reset()
                return nil
            }
            joined.append(chunk)
        }
        reset()
        return Self.parse(joined)
    }

    public func reset() {
        slices.removeAll(keepingCapacity: false)
        total = 0
    }

    /// 解析重组后的 Mass 文件载荷：[idLen u8][id UTF-8][flag u8][reserved 4B][content][CRC32 LE]
    public static func parse(_ joined: Data) -> File? {
        let b = [UInt8](joined)
        guard b.count > 10 else { return nil }
        let idLen = Int(b[0])
        let header = 1 + idLen + 1 + 4
        guard b.count >= header + 4 else { return nil }
        let bodyEnd = b.count - 4
        let expectedCrc = UInt32(b[bodyEnd])
            | (UInt32(b[bodyEnd + 1]) << 8)
            | (UInt32(b[bodyEnd + 2]) << 16)
            | (UInt32(b[bodyEnd + 3]) << 24)
        let calcCrc = crc32(b[0..<bodyEnd])
        let idStr = String(bytes: b[1..<(1 + idLen)], encoding: .utf8) ?? ""
        let flag = Int(b[1 + idLen])
        let content = Data(b[header..<bodyEnd])
        return File(id: idStr, flag: flag, content: content, crcOk: expectedCrc == calcCrc)
    }

    public static func crc32<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ crc32Table[idx]
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()
}

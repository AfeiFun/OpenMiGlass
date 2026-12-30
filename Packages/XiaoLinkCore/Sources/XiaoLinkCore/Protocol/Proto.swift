import Foundation

/// 轻量级无依赖 Protobuf Wire 编解码器（对齐 Android xiaolink Proto.kt）
public enum Proto {
    public struct Field: Equatable, Sendable {
        public let number: Int
        public let wireType: Int
        public let value: UInt64
        public let data: Data

        public init(number: Int, wireType: Int, value: UInt64 = 0, data: Data = Data()) {
            self.number = number
            self.wireType = wireType
            self.value = value
            self.data = data
        }
    }

    public enum Error: Swift.Error, LocalizedError {
        case payloadTooLarge
        case truncatedVarint
        case varintOverflow
        case truncatedField
        case tooManyFields
        case invalidFieldNumber
        case invalidFieldLength
        case unsupportedWireType(Int)

        public var errorDescription: String? {
            switch self {
            case .payloadTooLarge: return L("Protobuf 负载过大", "Protobuf payload too large")
            case .truncatedVarint: return L("Varint 截断", "Truncated varint")
            case .varintOverflow: return L("Varint 溢出", "Varint overflow")
            case .truncatedField: return L("字段数据截断", "Truncated field")
            case .tooManyFields: return L("字段数量超限", "Too many protobuf fields")
            case .invalidFieldNumber: return L("非法字段号", "Invalid field number")
            case .invalidFieldLength: return L("非法字段长度", "Invalid field length")
            case .unsupportedWireType(let w): return L("不支持的 Wire 类型 \(w)", "Unsupported wire type \(w)")
            }
        }
    }

    public final class Writer {
        private var output = Data()

        public init() {}

        private func writeVarint(_ value: UInt64) {
            var remaining = value
            while (remaining & ~0x7F) != 0 {
                output.append(UInt8((remaining & 0x7F) | 0x80))
                remaining >>= 7
            }
            output.append(UInt8(remaining))
        }

        private func writeTag(field: Int, wire: Int) {
            precondition(field >= 1 && field <= 0x1FFF_FFFF, "Invalid protobuf field")
            writeVarint((UInt64(field) << 3) | UInt64(wire))
        }

        public func uint(_ field: Int, _ value: UInt64) {
            writeTag(field: field, wire: 0)
            writeVarint(value)
        }

        public func uint(_ field: Int, _ value: Int) {
            precondition(value >= 0)
            uint(field, UInt64(value))
        }

        public func uint(_ field: Int, _ value: Int64) {
            precondition(value >= 0)
            uint(field, UInt64(value))
        }

        /// sint32 (ZigZag)
        public func sint(_ field: Int, _ value: Int32) {
            writeTag(field: field, wire: 0)
            let zigzag = UInt32(bitPattern: (value << 1) ^ (value >> 31))
            writeVarint(UInt64(zigzag))
        }

        public func bytes(_ field: Int, _ value: Data) {
            writeTag(field: field, wire: 2)
            writeVarint(UInt64(value.count))
            output.append(value)
        }

        public func string(_ field: Int, _ value: String) {
            bytes(field, Data(value.utf8))
        }

        public func float(_ field: Int, _ value: Float) {
            writeTag(field: field, wire: 5)
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { output.append(contentsOf: $0) }
        }

        public func message(_ field: Int, _ block: (Writer) -> Void) {
            bytes(field, Proto.encode(block))
        }

        public func field(_ f: Field) {
            writeTag(field: f.number, wire: f.wireType)
            switch f.wireType {
            case 0:
                writeVarint(f.value)
            case 2:
                writeVarint(UInt64(f.data.count))
                output.append(f.data)
            default:
                output.append(f.data)
            }
        }

        fileprivate func result() -> Data { output }
    }

    public static func encode(_ block: (Writer) -> Void) -> Data {
        let writer = Writer()
        block(writer)
        return writer.result()
    }

    public static func decode(_ input: Data) throws -> [Field] {
        guard input.count <= 1_048_576 else { throw Error.payloadTooLarge }
        let bytes = [UInt8](input)
        var offset = 0

        func readVarint() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<10 {
                guard offset < bytes.count else { throw Error.truncatedVarint }
                let next = bytes[offset]
                offset += 1
                if index == 9 && next > 1 { throw Error.varintOverflow }
                value |= UInt64(next & 0x7F) << (index * 7)
                if (next & 0x80) == 0 { return value }
            }
            throw Error.varintOverflow
        }

        func take(_ count: Int) throws -> Data {
            guard count >= 0 && count <= bytes.count - offset else { throw Error.truncatedField }
            let slice = Data(bytes[offset..<(offset + count)])
            offset += count
            return slice
        }

        var result: [Field] = []
        while offset < bytes.count {
            guard result.count < 65_536 else { throw Error.tooManyFields }
            let tag = try readVarint()
            let number = tag >> 3
            guard number >= 1 && number <= 0x1FFF_FFFF else { throw Error.invalidFieldNumber }
            let wire = Int(tag & 7)
            switch wire {
            case 0:
                result.append(Field(number: Int(number), wireType: wire, value: try readVarint()))
            case 1:
                result.append(Field(number: Int(number), wireType: wire, data: try take(8)))
            case 2:
                let length = try readVarint()
                guard length <= UInt64(bytes.count - offset) else { throw Error.invalidFieldLength }
                result.append(Field(number: Int(number), wireType: wire, data: try take(Int(length))))
            case 5:
                result.append(Field(number: Int(number), wireType: wire, data: try take(4)))
            default:
                throw Error.unsupportedWireType(wire)
            }
        }
        return result
    }

    public static func scalar(_ fields: [Field], _ number: Int) -> Int64? {
        fields.last(where: { $0.number == number && $0.wireType == 0 }).map { Int64(bitPattern: $0.value) }
    }

    public static func bytes(_ fields: [Field], _ number: Int) -> Data? {
        fields.last(where: { $0.number == number && $0.wireType == 2 })?.data
    }

    public static func string(_ fields: [Field], _ number: Int) -> String? {
        bytes(fields, number).flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    public static func fromHex(_ text: String) -> Data? {
        let clean = text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ":", with: "")
        guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        return out
    }
}

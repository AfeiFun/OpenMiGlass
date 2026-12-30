import Foundation

/// FLV 音视频 Tag 解析（AVC / HEVC / AAC，对齐 Android xiaolink Flv.kt）
public enum Flv {
    public enum Codec: String, Sendable {
        case avc = "AVC"
        case hevc = "HEVC"
    }

    public struct VideoConfig: Equatable, Sendable {
        public let codec: Codec
        public let nalus: [Data]
        public let lengthSize: Int
    }

    public struct VideoFrame: Sendable {
        public let codec: Codec
        public let key: Bool
        public let data: Data
    }

    public enum VideoTag: Sendable {
        case config(VideoConfig)
        case frame(VideoFrame)
        case unsupported(String)
    }

    public struct AudioConfig: Equatable, Sendable {
        public let specConfig: Data
        public let sampleRate: Int
        public let channels: Int
    }

    public enum AudioTag: Sendable {
        case config(AudioConfig)
        case frame(Data)
        case unsupported(String)
    }

    private static let aacSampleRates = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
    ]

    public static func parseVideo(_ tag: Data) -> VideoTag? {
        guard tag.count >= 5 else { return nil }
        let b = [UInt8](tag)
        let b0 = Int(b[0])
        let key = ((b0 >> 4) & 7) == 1

        if (b0 & 0x80) != 0 {
            let fourCc = String(bytes: b[1..<5], encoding: .ascii) ?? ""
            let codec: Codec
            switch fourCc {
            case "avc1": codec = .avc
            case "hvc1": codec = .hevc
            default: return .unsupported("FourCC \(fourCc)")
            }
            switch b0 & 15 {
            case 0:
                return parseVideoConfig(codec: codec, bytes: b, start: 5).map { .config($0) }
            case 1:
                return b.count > 8 ? .frame(VideoFrame(codec: codec, key: key, data: Data(b[8...]))) : nil
            case 3:
                return .frame(VideoFrame(codec: codec, key: key, data: Data(b[5...])))
            default:
                return nil
            }
        }

        let codec: Codec
        switch b0 & 15 {
        case 7: codec = .avc
        case 12: codec = .hevc
        default: return .unsupported("codec id \(b0 & 15)")
        }
        switch b[1] {
        case 0:
            return parseVideoConfig(codec: codec, bytes: b, start: 5).map { .config($0) }
        case 1:
            return .frame(VideoFrame(codec: codec, key: key, data: Data(b[5...])))
        default:
            return nil
        }
    }

    private static func parseVideoConfig(codec: Codec, bytes b: [UInt8], start: Int) -> VideoConfig? {
        func u16(_ o: Int) -> Int? {
            guard o + 2 <= b.count else { return nil }
            return (Int(b[o]) << 8) | Int(b[o + 1])
        }
        var nalus: [Data] = []
        var p = 0
        func take() -> Bool {
            guard let n = u16(p), p + 2 + n <= b.count else { return false }
            nalus.append(Data(b[(p + 2)..<(p + 2 + n)]))
            p += 2 + n
            return true
        }

        let lengthSize: Int
        if codec == .avc {
            guard start + 6 <= b.count else { return nil }
            lengthSize = Int(b[start + 4] & 3) + 1
            let spsCount = Int(b[start + 5] & 31)
            p = start + 6
            for _ in 0..<spsCount { if !take() { return nil } }
            guard p < b.count else { return nil }
            let ppsCount = Int(b[p])
            p += 1
            for _ in 0..<ppsCount { if !take() { return nil } }
        } else {
            guard start + 23 <= b.count else { return nil }
            lengthSize = Int(b[start + 21] & 3) + 1
            let arrays = Int(b[start + 22])
            p = start + 23
            for _ in 0..<arrays {
                guard let count = u16(p + 1) else { return nil }
                p += 3
                for _ in 0..<count { if !take() { return nil } }
            }
        }
        return VideoConfig(codec: codec, nalus: nalus, lengthSize: lengthSize)
    }

    public static func parseAudio(_ tag: Data) -> AudioTag? {
        guard tag.count >= 2 else { return nil }
        let b = [UInt8](tag)
        let b0 = Int(b[0])
        let soundFormat = b0 >> 4
        guard soundFormat == 10 else { return .unsupported("codec id \(soundFormat)") }
        switch b[1] {
        case 0:
            return parseAudioConfig(bytes: b, flvHeader: b0).map { .config($0) }
        case 1:
            return b.count > 2 ? .frame(Data(b[2...])) : nil
        default:
            return nil
        }
    }

    private static func parseAudioConfig(bytes b: [UInt8], flvHeader: Int) -> AudioConfig? {
        guard b.count >= 4 else { return nil }
        let spec = Array(b[2...])
        var bitPos = 0
        func readBits(_ count: Int) -> Int? {
            var v = 0
            for _ in 0..<count {
                let byteIdx = bitPos >> 3
                guard byteIdx < spec.count else { return nil }
                let bit = (Int(spec[byteIdx]) >> (7 - (bitPos & 7))) & 1
                v = (v << 1) | bit
                bitPos += 1
            }
            return v
        }
        guard var aot = readBits(5) else { return nil }
        if aot == 31 {
            guard let ext = readBits(6) else { return nil }
            aot = 32 + ext
        }
        guard let freqIdx = readBits(4) else { return nil }
        let sampleRate: Int
        if freqIdx == 15 {
            guard let custom = readBits(24), custom > 0 else { return nil }
            sampleRate = custom
        } else if freqIdx < aacSampleRates.count {
            sampleRate = aacSampleRates[freqIdx]
        } else {
            return nil
        }
        guard let chanCfg = readBits(4) else { return nil }
        let channels: Int
        switch chanCfg {
        case 1...6: channels = chanCfg
        case 7: channels = 8
        case 0: channels = (flvHeader & 1) != 0 ? 2 : 1
        default: return nil
        }
        return AudioConfig(specConfig: Data(spec), sampleRate: sampleRate, channels: channels)
    }

    /// 归一化为 4 字节长度前缀（AVCC/HVCC），供 VideoToolbox CMBlockBuffer 直接解码
    public static func toFourByteLengthPrefixed(_ data: Data, lengthSize: Int) -> Data {
        if lengthSize == 4 { return data }
        let b = [UInt8](data)
        var out = Data(capacity: b.count + 16)
        var p = 0
        while p + lengthSize <= b.count {
            var n = 0
            for i in 0..<lengthSize { n = (n << 8) | Int(b[p + i]) }
            p += lengthSize
            guard n >= 0, n <= b.count - p else { break }
            var beLen = UInt32(n).bigEndian
            withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
            out.append(contentsOf: b[p..<(p + n)])
            p += n
        }
        return out
    }
}

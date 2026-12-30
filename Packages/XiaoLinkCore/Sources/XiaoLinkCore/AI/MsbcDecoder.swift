import Foundation

/// 纯 Swift mSBC 语音解码器（16 kHz mono, 15 blocks, 8 subbands, bitpool 26, 57B/帧 → 240B s16le PCM）
/// 1:1 对齐 Android xiaolink MsbcDecoder.kt 与 A2DP 规范 Appendix B
public final class MsbcDecoder {
    public static let frameLen = 57
    public static let pcmBytesPerFrame = 240
    private static let syncByte: UInt8 = 0xAD
    private static let subbands = 8
    private static let blocks = 15
    private static let bitpool = 26
    private static let gain: Double = -8.0
    private static let offset16k = [-2, 0, 0, 0, 0, 0, 0, 1]

    private static let matrixN: [[Double]] = (0..<16).map { k in
        (0..<subbands).map { i in
            cos((Double(i) + 0.5) * Double(k + 4) * Double.pi / 8.0)
        }
    }

    private static let protoD: [Double] = [
        0.00000000E+00, 1.56575398E-04, 3.43256425E-04, 5.54620202E-04,
        8.23919506E-04, 1.13992507E-03, 1.47640169E-03, 1.78371725E-03,
        2.01182542E-03, 2.10371989E-03, 1.99454554E-03, 1.61656283E-03,
        9.02154502E-04, -1.78805361E-04, -1.64973098E-03, -3.49717454E-03,
        5.65949473E-03, 8.02941163E-03, 1.04584443E-02, 1.27472335E-02,
        1.46525263E-02, 1.59045603E-02, 1.62208471E-02, 1.53184106E-02,
        1.29371806E-02, 8.85757540E-03, 2.92408442E-03, -4.91578024E-03,
        -1.46404076E-02, -2.61098752E-02, -3.90751381E-02, -5.31873032E-02,
        6.79989431E-02, 8.29847578E-02, 9.75753918E-02, 1.11196689E-01,
        1.23264548E-01, 1.33264415E-01, 1.40753505E-01, 1.45389847E-01,
        1.46955068E-01, 1.45389847E-01, 1.40753505E-01, 1.33264415E-01,
        1.23264548E-01, 1.11196689E-01, 9.75753918E-02, 8.29847578E-02,
        -6.79989431E-02, -5.31873032E-02, -3.90751381E-02, -2.61098752E-02,
        -1.46404076E-02, -4.91578024E-03, 2.92408442E-03, 8.85757540E-03,
        1.29371806E-02, 1.53184106E-02, 1.62208471E-02, 1.59045603E-02,
        1.46525263E-02, 1.27472335E-02, 1.04584443E-02, 8.02941163E-03,
        -5.65949473E-03, -3.49717454E-03, -1.64973098E-03, -1.78805361E-04,
        9.02154502E-04, 1.61656283E-03, 1.99454554E-03, 2.10371989E-03,
        2.01182542E-03, 1.78371725E-03, 1.47640169E-03, 1.13992507E-03,
        8.23919506E-04, 5.54620202E-04, 3.43256425E-04, 1.56575398E-04,
    ]

    private var v = [Double](repeating: 0.0, count: 160)
    private var pending = [UInt8]()

    public init() {}

    public func reset() {
        for i in 0..<v.count { v[i] = 0.0 }
        pending.removeAll(keepingCapacity: true)
    }

    public func decode(_ input: Data) -> Data {
        pending.append(contentsOf: input)
        var out = [UInt8]()
        out.reserveCapacity((pending.count / Self.frameLen + 1) * Self.pcmBytesPerFrame)

        var pos = 0
        while pos + Self.frameLen <= pending.count {
            if pending[pos] != Self.syncByte || pending[pos + 1] != 0 || pending[pos + 2] != 0 {
                pos += 1
                continue
            }
            decodeFrame(pending, start: pos, out: &out)
            pos += Self.frameLen
        }
        if pos > 0 {
            pending.removeFirst(pos)
        }
        return Data(out)
    }

    private func decodeFrame(_ frame: [UInt8], start: Int, out: inout [UInt8]) {
        var byteIdx = start + 4 // skip sync(1) + reserved(2) + crc(1)
        var bitIdx = 0

        func readBits(_ n: Int) -> Int {
            var r = 0
            for _ in 0..<n {
                r = (r << 1) | ((Int(frame[byteIdx]) >> (7 - bitIdx)) & 1)
                bitIdx += 1
                if bitIdx == 8 {
                    bitIdx = 0
                    byteIdx += 1
                }
            }
            return r
        }

        var scale = [Int](repeating: 0, count: Self.subbands)
        for i in 0..<Self.subbands {
            scale[i] = readBits(4)
        }
        let alloc = allocate(scale: scale)
        var sb = [Double](repeating: 0.0, count: Self.subbands)
        for _ in 0..<Self.blocks {
            for i in 0..<Self.subbands {
                let n = alloc[i]
                if n == 0 {
                    sb[i] = 0.0
                } else {
                    let levels = Double((1 << n) - 1)
                    let sample = Double(readBits(n))
                    sb[i] = Double(1 << (scale[i] + 1)) * ((2.0 * sample + 1.0) / levels - 1.0)
                }
            }
            synthesize(sb, out: &out)
        }
    }

    private func allocate(scale: [Int]) -> [Int] {
        var need = [Int](repeating: 0, count: Self.subbands)
        for sb in 0..<Self.subbands {
            if scale[sb] == 0 {
                need[sb] = -5
            } else {
                let loudness = scale[sb] - Self.offset16k[sb]
                need[sb] = loudness > 0 ? loudness / 2 : loudness
            }
        }
        var slice = (need.max() ?? 0) + 1
        var count = 0
        var sliceCount = 0
        repeat {
            slice -= 1
            count += sliceCount
            sliceCount = 0
            for n in need {
                if n > slice + 1 && n < slice + 16 {
                    sliceCount += 1
                } else if n == slice + 1 {
                    sliceCount += 2
                }
            }
        } while count + sliceCount < Self.bitpool

        if count + sliceCount == Self.bitpool {
            count += sliceCount
            slice -= 1
        }
        var bits = [Int](repeating: 0, count: Self.subbands)
        for sb in 0..<Self.subbands {
            bits[sb] = need[sb] < slice + 2 ? 0 : min(need[sb] - slice, 16)
        }
        var sb = 0
        while count < Self.bitpool && sb < Self.subbands {
            if (2...15).contains(bits[sb]) {
                bits[sb] += 1
                count += 1
            } else if need[sb] == slice + 1 && Self.bitpool > count + 1 {
                bits[sb] = 2
                count += 2
            }
            sb += 1
        }
        sb = 0
        while count < Self.bitpool && sb < Self.subbands {
            if bits[sb] < 16 {
                bits[sb] += 1
                count += 1
            }
            sb += 1
        }
        return bits
    }

    private func synthesize(_ s: [Double], out: inout [UInt8]) {
        for idx in stride(from: 159, through: 16, by: -1) {
            v[idx] = v[idx - 16]
        }
        for k in 0..<16 {
            var sum = 0.0
            let row = Self.matrixN[k]
            for i in 0..<Self.subbands {
                sum += row[i] * s[i]
            }
            v[k] = sum
        }
        for j in 0..<Self.subbands {
            var x = 0.0
            for i in 0..<5 {
                x += v[i * 32 + j] * Self.protoD[i * 16 + j]
                x += v[i * 32 + 24 + j] * Self.protoD[i * 16 + 8 + j]
            }
            let rounded = Int((x * Self.gain).rounded())
            let clamped = max(-32768, min(32767, rounded))
            let u = UInt16(bitPattern: Int16(clamped))
            out.append(UInt8(u & 0xFF))
            out.append(UInt8((u >> 8) & 0xFF))
        }
    }
}

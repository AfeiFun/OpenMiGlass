import Foundation

/// s16le PCM 下混单声道 + 重采样至 16 kHz（对齐 Android xiaolink PcmResampler.kt）
public enum PcmResampler {
    public static let targetRate = 16_000

    public static func to16kMono(pcm: Data, sampleRate: Int, channels: Int) -> Data {
        guard !pcm.isEmpty, sampleRate > 0, channels > 0 else { return Data() }
        let frameBytes = channels * 2
        let inFrames = pcm.count / frameBytes
        guard inFrames > 0 else { return Data() }
        if sampleRate == targetRate && channels == 1 {
            return Data(pcm.prefix(inFrames * 2))
        }

        let b = [UInt8](pcm)
        var mono = [Int16](repeating: 0, count: inFrames)
        if channels == 1 {
            for i in 0..<inFrames {
                mono[i] = readS16Le(b, i * 2)
            }
        } else if channels == 2 {
            for i in 0..<inFrames {
                let o = i * 4
                let l = Int(readS16Le(b, o))
                let r = Int(readS16Le(b, o + 2))
                mono[i] = Int16((l + r) / 2)
            }
        } else {
            for i in 0..<inFrames {
                let base = i * frameBytes
                var sum = 0
                for c in 0..<channels {
                    sum += Int(readS16Le(b, base + c * 2))
                }
                mono[i] = Int16(sum / channels)
            }
        }

        if sampleRate == targetRate {
            return encodeS16Le(mono)
        }

        if sampleRate == 48_000 {
            let outFrames = inFrames / 3
            guard outFrames > 0 else { return Data() }
            var out = [UInt8](repeating: 0, count: outFrames * 2)
            for i in 0..<outFrames {
                let idx = i * 3
                let v = (Int(mono[idx]) + Int(mono[idx + 1]) + Int(mono[idx + 2])) / 3
                writeS16Le(&out, i * 2, v)
            }
            return Data(out)
        }

        let outFrames = Int((Int64(inFrames) * Int64(targetRate)) / Int64(sampleRate))
        guard outFrames > 0 else { return Data() }
        var out = [UInt8](repeating: 0, count: outFrames * 2)
        let step = Double(sampleRate) / Double(targetRate)
        let last = inFrames - 1
        for i in 0..<outFrames {
            let pos = Double(i) * step
            let idx = min(Int(pos), last)
            let frac = pos - Double(idx)
            let s0 = Double(mono[idx])
            let s1 = Double(mono[idx < last ? idx + 1 : last])
            let v = Int(s0 + (s1 - s0) * frac)
            let clamped = max(Int(Int16.min), min(Int(Int16.max), v))
            writeS16Le(&out, i * 2, clamped)
        }
        return Data(out)
    }

    private static func readS16Le(_ b: [UInt8], _ o: Int) -> Int16 {
        Int16(bitPattern: UInt16(b[o]) | (UInt16(b[o + 1]) << 8))
    }

    private static func writeS16Le(_ out: inout [UInt8], _ o: Int, _ v: Int) {
        let u = UInt16(bitPattern: Int16(clamping: v))
        out[o] = UInt8(u & 0xFF)
        out[o + 1] = UInt8((u >> 8) & 0xFF)
    }

    private static func encodeS16Le(_ samples: [Int16]) -> Data {
        var out = [UInt8](repeating: 0, count: samples.count * 2)
        for i in 0..<samples.count {
            writeS16Le(&out, i * 2, Int(samples[i]))
        }
        return Data(out)
    }
}

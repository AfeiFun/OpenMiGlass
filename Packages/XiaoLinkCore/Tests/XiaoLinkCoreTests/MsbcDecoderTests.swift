import Foundation
import XCTest
@testable import XiaoLinkCore

final class MsbcDecoderTests: XCTestCase {
    private func loadResource(_ name: String, ext: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Resources"))
        return try Data(contentsOf: url)
    }

    private func toSamples(_ data: Data) -> [Int16] {
        let b = [UInt8](data)
        return (0..<(b.count / 2)).map { i in
            Int16(bitPattern: UInt16(b[2 * i]) | (UInt16(b[2 * i + 1]) << 8))
        }
    }

    func testMatchesFfmpegReferenceSnrOver60dB() throws {
        let msbc = try loadResource("signal", ext: "msbc")
        let ref = try loadResource("signal", ext: "pcm")
        let pcm = MsbcDecoder().decode(msbc)
        XCTAssertEqual(pcm.count, ref.count)

        let a = toSamples(pcm)
        let r = toSamples(ref)
        var signalPower = 0.0
        var noisePower = 0.0
        for i in 0..<r.count {
            let rv = Double(r[i])
            let diff = Double(a[i]) - rv
            signalPower += rv * rv
            noisePower += diff * diff
        }
        let snr = 10.0 * log10(signalPower / max(noisePower, 1.0))
        XCTAssertGreaterThan(snr, 60.0, "mSBC 解码 SNR 应大于 60 dB，实测 \(snr) dB")
    }

    func testSplitPacketsAndLeadingGarbage() throws {
        let msbc = try loadResource("signal", ext: "msbc")
        let whole = MsbcDecoder().decode(msbc)

        let dec = MsbcDecoder()
        var chunked = Data()
        var pos = 0
        var toggle = false
        while pos < msbc.count {
            let step = toggle ? 100 : 570
            toggle.toggle()
            let end = min(msbc.count, pos + step)
            chunked.append(dec.decode(msbc[pos..<end]))
            pos = end
        }
        XCTAssertEqual(chunked, whole)

        let prefix10 = msbc.prefix(MsbcDecoder.frameLen * 10)
        let clean = MsbcDecoder().decode(Data(prefix10))
        var dirty = Data([1, 2, 3])
        dirty.append(prefix10)
        XCTAssertEqual(MsbcDecoder().decode(dirty), clean)
    }
}

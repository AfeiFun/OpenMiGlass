import Foundation
import Network
import XCTest
@testable import XiaoLinkCore

final class RtmpFlvResamplerTests: XCTestCase {
    func testAmf0EncodeDecodeRoundTrip() {
        let encoded = Amf0.encode([
            "connect", 1.0,
            ["app": "live", "flashVer": "FMLE/3.0"] as [String: Any?],
            true, nil,
        ])
        let decoded = Amf0.decode(encoded)
        XCTAssertEqual(decoded.count, 5)
        XCTAssertEqual(decoded[0] as? String, "connect")
        XCTAssertEqual(decoded[1] as? Double, 1.0)
        let obj = decoded[2] as? [String: Any?]
        XCTAssertEqual(obj?["app"] as? String, "live")
        XCTAssertEqual(decoded[3] as? Bool, true)
        XCTAssertNil(decoded[4])
    }

    func testFlvAudioConfigAndPcmResampler() {
        // AAC-LC (AOT=2), 48 kHz (idx=3), stereo (ch=2) => 0x11 0x90
        let tag = Data([0xAF, 0x00, 0x11, 0x90])
        if case .config(let cfg) = Flv.parseAudio(tag) {
            XCTAssertEqual(cfg.sampleRate, 48_000)
            XCTAssertEqual(cfg.channels, 2)
        } else {
            XCTFail("期望解析出 AAC AudioConfig")
        }

        // 48 kHz stereo (3 frames = 12 bytes) -> 16 kHz mono (1 frame = 2 bytes)
        var stereo = Data()
        for sample: Int16 in [300, 300, 600, 600, 900, 900] {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { stereo.append(contentsOf: $0) }
        }
        let mono16k = PcmResampler.to16kMono(pcm: stereo, sampleRate: 48_000, channels: 2)
        XCTAssertEqual(mono16k.count, 2)
        let val = Int16(bitPattern: UInt16(mono16k[0]) | (UInt16(mono16k[1]) << 8))
        XCTAssertEqual(val, 600)
    }

    func testRtmpServerLoopbackHandshakeAndPublish() throws {
        let publishedExp = expectation(description: "RTMP publish received")
        let videoExp = expectation(description: "RTMP video received")
        var receivedVideo = Data()

        let server = RtmpServer(port: 0, callbacks: RtmpServer.Callbacks(
            onPublish: { _, app, stream in
                if app == "live" && stream == "xiaolink" {
                    publishedExp.fulfill()
                }
            },
            onVideo: { _, data in
                receivedVideo = data
                videoExp.fulfill()
            }
        ))
        try server.start()
        defer { server.stop() }

        // 等待端口绑定就绪
        let deadline = Date().addingTimeInterval(3)
        while server.boundPort == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(server.boundPort, 0)

        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.boundPort)!, using: .tcp)
        let queue = DispatchQueue(label: "test-rtmp-client")
        let readyExp = expectation(description: "client connected")
        conn.stateUpdateHandler = { st in
            if case .ready = st { readyExp.fulfill() }
        }
        conn.start(queue: queue)
        wait(for: [readyExp], timeout: 3)

        // 发送 C0 + C1
        var c0c1 = Data([3])
        c0c1.append(Data(repeating: 0x42, count: 1536))
        conn.send(content: c0c1, completion: .idempotent)

        // 读取 S0+S1+S2 (3073 bytes)
        let handshakeExp = expectation(description: "handshake reply")
        func readExact(_ n: Int, acc: Data = Data()) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: n - acc.count) { data, _, _, _ in
                var next = acc
                if let data { next.append(data) }
                if next.count >= n {
                    handshakeExp.fulfill()
                } else {
                    readExact(n, acc: next)
                }
            }
        }
        readExact(3073)
        wait(for: [handshakeExp], timeout: 3)

        // 发送 C2 + connect + publish + 1 video message
        func rtmpChunk(csid: UInt8, type: UInt8, streamId: UInt32, payload: Data) -> Data {
            var out = Data()
            out.append(csid)
            out.append(contentsOf: [0, 0, 0])
            out.append(UInt8((payload.count >> 16) & 0xFF))
            out.append(UInt8((payload.count >> 8) & 0xFF))
            out.append(UInt8(payload.count & 0xFF))
            out.append(type)
            out.append(UInt8(streamId & 0xFF))
            out.append(UInt8((streamId >> 8) & 0xFF))
            out.append(UInt8((streamId >> 16) & 0xFF))
            out.append(UInt8((streamId >> 24) & 0xFF))
            out.append(payload)
            return out
        }

        var stream = Data(repeating: 0x42, count: 1536) // C2
        stream.append(rtmpChunk(csid: 3, type: 20, streamId: 0, payload: Amf0.encode(["connect", 1.0, ["app": "live"] as [String: Any?]])))
        stream.append(rtmpChunk(csid: 3, type: 20, streamId: 1, payload: Amf0.encode(["publish", 2.0, nil, "xiaolink", "live"])))
        let videoTag = Data([0x17, 0x01, 0x00, 0x00, 0x00, 0xAA, 0xBB])
        stream.append(rtmpChunk(csid: 4, type: 9, streamId: 1, payload: videoTag))
        conn.send(content: stream, completion: .idempotent)

        wait(for: [publishedExp, videoExp], timeout: 3)
        XCTAssertEqual(receivedVideo, videoTag)
        conn.cancel()
    }
}

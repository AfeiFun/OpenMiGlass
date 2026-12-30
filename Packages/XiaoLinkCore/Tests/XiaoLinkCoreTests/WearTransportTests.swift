import Foundation
import XCTest
@testable import XiaoLinkCore

final class WearTransportTests: XCTestCase {
    func testV2NegotiationAndMessaging() throws {
        var sentFrames: [Data] = []
        var received: [(Int, Bool, Data)] = []
        var negotiatedVersion = ""

        let transport = WearTransport(
            send: { sentFrames.append($0) },
            onMessage: { ch, enc, payload in received.append((ch, enc, payload)) },
            onReady: { negotiatedVersion = $0 }
        )

        try transport.start()
        XCTAssertEqual(sentFrames.count, 1)
        XCTAssertEqual(sentFrames[0].prefix(3), Data([0xBA, 0xDC, 0xFE]))

        // 模拟设备回复协议版本 2.0
        let versionReply = WearTransport.v1Frame(channel: 0, opcode: 0, sequence: 0, dataType: 0, payload: Data([2, 0]))
        try transport.receive(versionReply)
        XCTAssertEqual(transport.version, "2.0")
        XCTAssertTrue(transport.isV2)
        XCTAssertEqual(sentFrames.count, 2) // 发出了 L1 startConfig

        // 模拟设备回复 L1 config ack (cmd=2, MPS=4096)
        let cfgAck = WearTransport.l1Frame(type: 2, sequence: 0, payload: Data([2, 2, 2, 0, 0x00, 0x10]))
        try transport.receive(cfgAck)
        XCTAssertTrue(transport.ready)
        XCTAssertEqual(negotiatedVersion, "2.0")

        // 发送业务消息
        try transport.sendMessage(Data([0xDE, 0xAD, 0xBE, 0xEF]), encrypted: true)
        XCTAssertEqual(sentFrames.count, 3)

        // 模拟收到设备推送数据帧 (ch=1, encrypted=true)
        var l2 = Data([1, 2])
        l2.append(Data([1, 2, 3, 4]))
        let dataFrame = WearTransport.l1Frame(type: 3, sequence: 0, payload: l2)
        // 拆成两个字节流碎片喂入，测试粘包/拆包
        try transport.receive(dataFrame.prefix(5))
        try transport.receive(dataFrame.dropFirst(5))

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0].0, 1)
        XCTAssertEqual(received[0].1, true)
        XCTAssertEqual(received[0].2, Data([1, 2, 3, 4]))
    }
}

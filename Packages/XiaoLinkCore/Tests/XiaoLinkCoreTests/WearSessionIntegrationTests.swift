import Foundation
import XCTest
@testable import XiaoLinkCore

final class WearSessionIntegrationTests: XCTestCase {
    func testFullWearSessionAuthAndEncryptedRoundTrip() throws {
        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let deviceRandom = Data((0..<16).map { UInt8($0 + 1) })
        let readyExp = expectation(description: "Session ready")
        let packetExp = expectation(description: "Encrypted packet received")
        let voiceExp = expectation(description: "Voice channel data received")

        var deviceKeys: WearCrypto.Keys?
        var deviceRxSeq = 0
        var deviceTxSeq = 0
        var receivedPacket = Data()
        var receivedVoice = Data()
        var sessionRef: WearSession!

        func sendFromDeviceToApp(l1Type: Int, seq: Int, payload: Data) {
            let frame = WearTransport.l1Frame(type: l1Type, sequence: seq, payload: payload)
            sessionRef.receive(frame)
        }

        sessionRef = WearSession(
            token: token,
            phoneModel: "MacBook",
            sdkInt: 34,
            write: { bytes in
                // 模拟设备端处理 App 发出的帧
                let b = [UInt8](bytes)
                if b.count >= 3 && b[0] == 0xBA && b[1] == 0xDC && b[2] == 0xFE {
                    // 回复 V2 版本 2.0
                    let vReply = WearTransport.v1Frame(channel: 0, opcode: 0, sequence: 0, dataType: 0, payload: Data([2, 0]))
                    sessionRef.receive(vReply)
                    return
                }
                guard b.count >= 8, b[0] == 0xA5, b[1] == 0xA5 else { return }
                let type = Int(b[2] & 15)
                let seq = Int(b[3])
                let payload = Data(b[8...])
                if type == 2 && payload.first == 1 {
                    // 回复 L1 config ack
                    sendFromDeviceToApp(l1Type: 2, seq: 0, payload: Data([2, 2, 2, 0, 0x00, 0x10]))
                } else if type == 3 {
                    // 先回 ACK
                    sendFromDeviceToApp(l1Type: 1, seq: seq, payload: Data())
                    deviceRxSeq = (seq + 1) & 0xFF
                    guard payload.count >= 2 else { return }
                    let ch = Int(payload[0])
                    let enc = payload[1] == 2
                    let body = Data(payload.dropFirst(2))
                    if ch == 1 && !enc {
                        // 解析 AppVerify (id 26) 或 AppConfirm (id 27)
                        guard let env = try? Proto.decode(body), let id = Proto.scalar(env, 2) else { return }
                        if id == 26 {
                            let acc = try! Proto.decode(Proto.bytes(env, 3)!)
                            let v30 = try! Proto.decode(Proto.bytes(acc, 30)!)
                            let appRandom = Proto.bytes(v30, 1)!
                            let k = try! WearCrypto.derive(token: token, appRandom: appRandom, deviceRandom: deviceRandom)
                            deviceKeys = k
                            var devApp = deviceRandom
                            devApp.append(appRandom)
                            let devSign = WearCrypto.hmac(key: k.deviceKey, input: devApp)
                            let reply = Proto.encode { w in
                                w.uint(1, 1); w.uint(2, 26)
                                w.message(3) { accW in
                                    accW.message(31) { m in
                                        m.bytes(1, deviceRandom)
                                        m.bytes(2, devSign)
                                    }
                                }
                            }
                            var l2 = Data([1, 1]); l2.append(reply)
                            let s = deviceTxSeq; deviceTxSeq = (deviceTxSeq + 1) & 0xFF
                            sendFromDeviceToApp(l1Type: 3, seq: s, payload: l2)
                        } else if id == 27 {
                            let ok = Proto.encode { w in
                                w.uint(1, 1); w.uint(2, 27)
                                w.message(3) { accW in
                                    accW.message(33) { $0.uint(1, 1); $0.uint(2, 99) }
                                }
                            }
                            var l2 = Data([1, 1]); l2.append(ok)
                            let s = deviceTxSeq; deviceTxSeq = (deviceTxSeq + 1) & 0xFF
                            sendFromDeviceToApp(l1Type: 3, seq: s, payload: l2)
                        }
                    } else if ch == 1 && enc, let k = deviceKeys {
                        // 解密 App 发来的业务指令，回一个加密的电量包 + 一个语音通道包
                        let plainCmd = try! WearCrypto.ctr(key: k.appKey, data: body)
                        XCTAssertEqual(try? Proto.scalar(Proto.decode(plainCmd), 1), 2)

                        let batReply = GlassesCommands.system(97, payload: Proto.encode { w in
                            w.message(63) { m in m.uint(1, 92); m.uint(2, 0) }
                        })
                        let encBat = try! WearCrypto.ctr(key: k.deviceKey, data: batReply)
                        var l2Bat = Data([1, 2]); l2Bat.append(encBat)
                        let s1 = deviceTxSeq; deviceTxSeq = (deviceTxSeq + 1) & 0xFF
                        sendFromDeviceToApp(l1Type: 3, seq: s1, payload: l2Bat)

                        let voicePlain = Data([0x00, 0x43, 0x04, 0x00, 0x03, 0xAA, 0xBB, 0xCC])
                        let encVoice = try! WearCrypto.ctr(key: k.deviceKey, data: voicePlain)
                        var l2Voice = Data([3, 2]); l2Voice.append(encVoice)
                        let s2 = deviceTxSeq; deviceTxSeq = (deviceTxSeq + 1) & 0xFF
                        sendFromDeviceToApp(l1Type: 3, seq: s2, payload: l2Voice)
                    }
                }
            },
            callbacks: WearSession.Callbacks(
                onState: { state, _ in
                    if state == .ready { readyExp.fulfill() }
                },
                onPacket: { pkt in
                    receivedPacket = pkt
                    packetExp.fulfill()
                },
                onVoice: { data in
                    receivedVoice = data
                    voiceExp.fulfill()
                }
            )
        )

        sessionRef.start()
        wait(for: [readyExp], timeout: 3)

        sessionRef.send(GlassesCommands.deviceStatus())
        wait(for: [packetExp, voiceExp], timeout: 3)

        XCTAssertEqual(GlassesCommands.batteryCapacity(from: receivedPacket), 92)
        XCTAssertTrue(RecordAudio.isRecordAudio(receivedVoice))
        let chunk = RecordAudio.parse(receivedVoice)
        XCTAssertEqual(chunk?.format, RecordAudio.formatMsbc)
        XCTAssertEqual(chunk?.audio, Data([0xAA, 0xBB, 0xCC]))
        XCTAssertGreaterThan(deviceRxSeq, 0)

        sessionRef.close()
    }
}

import Foundation
import XCTest
@testable import XiaoLinkCore

final class WearCryptoAuthTests: XCTestCase {
    func testHkdfRfc5869Case1() throws {
        let ikm = Data(repeating: 0x0B, count: 22)
        let salt = Proto.fromHex("000102030405060708090a0b0c")!
        let info = Proto.fromHex("f0f1f2f3f4f5f6f7f8f9")!
        let okm = try WearCrypto.hkdf(ikm: ikm, salt: salt, info: info, length: 42)
        let expected = Proto.fromHex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")!
        XCTAssertEqual(okm, expected)
    }

    func testAesCtrAndCcmRoundTrip() throws {
        let key = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let plain = Data("Hello Xiaomi AI Glasses O95!".utf8)
        let ct = try WearCrypto.ctr(key: key, data: plain)
        XCTAssertNotEqual(ct, plain)
        let pt = try WearCrypto.ctr(key: key, data: ct)
        XCTAssertEqual(pt, plain)

        let nonce = Proto.fromHex("aabbccdd0000000000000000")!
        let aad = Data("bind-data".utf8)
        let ccmCt = try WearCrypto.ccmEncrypt(key: key, nonce: nonce, plaintext: plain, aad: aad)
        XCTAssertEqual(ccmCt.count, plain.count + 4)
        let ccmPt = try WearCrypto.ccmDecrypt(key: key, nonce: nonce, ciphertext: ccmCt, aad: aad)
        XCTAssertEqual(ccmPt, plain)

        var tampered = ccmCt
        tampered[0] ^= 0x01
        XCTAssertThrowsError(try WearCrypto.ccmDecrypt(key: key, nonce: nonce, ciphertext: tampered, aad: aad))
    }

    func testWearAuthHandshakeAgainstSimulatedDevice() throws {
        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let auth = WearAuth(token: token, phoneModel: "MacBookPro", sdkInt: 34)
        let verifyFields = try Proto.decode(auth.appVerify())
        XCTAssertEqual(Proto.scalar(verifyFields, 1), 1)
        XCTAssertEqual(Proto.scalar(verifyFields, 2), 26)
        let acc = try Proto.decode(Proto.bytes(verifyFields, 3)!)
        let v30 = try Proto.decode(Proto.bytes(acc, 30)!)
        let appRandom = Proto.bytes(v30, 1)!
        XCTAssertEqual(appRandom.count, 16)

        // 模拟设备端回包
        let deviceRandom = Data((0..<16).map { UInt8($0) })
        let k = try WearCrypto.derive(token: token, appRandom: appRandom, deviceRandom: deviceRandom)
        var devPlusApp = deviceRandom
        devPlusApp.append(appRandom)
        let deviceSign = WearCrypto.hmac(key: k.deviceKey, input: devPlusApp)

        let reply = Proto.encode { w in
            w.uint(1, 1)
            w.uint(2, 26)
            w.message(3) { accW in
                accW.message(31) { m in
                    m.bytes(1, deviceRandom)
                    m.bytes(2, deviceSign)
                }
            }
        }

        let confirmPacket = try auth.onDeviceVerify(reply)
        let cEnv = try Proto.decode(confirmPacket)
        let cAcc = try Proto.decode(Proto.bytes(cEnv, 3)!)
        let c32 = try Proto.decode(Proto.bytes(cAcc, 32)!)

        var appPlusDev = appRandom
        appPlusDev.append(deviceRandom)
        XCTAssertEqual(Proto.bytes(c32, 1), WearCrypto.hmac(key: k.appKey, input: appPlusDev))

        var nonce = k.appIv
        nonce.append(Data(repeating: 0, count: 8))
        let companion = try WearCrypto.ccmDecrypt(key: k.appKey, nonce: nonce, ciphertext: Proto.bytes(c32, 2)!)
        XCTAssertTrue(GlassesCommands.dump(companion).contains("\"MacBookPro\""))

        let ok = Proto.encode { w in
            w.uint(1, 1)
            w.uint(2, 27)
            w.message(3) { accW in
                accW.message(33) { $0.uint(1, 1) }
            }
        }
        let caps = try auth.onDeviceConfirm(ok)
        XCTAssertTrue(caps.contains("cap="))
    }

    func testWearAuthBleIosCompanionDeviceFields() throws {
        let token = Proto.fromHex("00112233445566778899aabbccddeeff")!
        let appRandom = Data(repeating: 0xAA, count: 16)
        let deviceRandom = Data(repeating: 0x55, count: 16)
        let auth = WearAuth(
            token: token,
            phoneModel: "iPhone",
            sdkInt: 18,
            deviceType: 1,
            appCapability: 0xFFFF_FFFF,
            appRandom: appRandom
        )
        _ = auth.appVerify()
        let k = try WearCrypto.derive(token: token, appRandom: appRandom, deviceRandom: deviceRandom)
        var devPlusApp = deviceRandom
        devPlusApp.append(appRandom)
        let reply = Proto.encode { w in
            w.uint(1, 1)
            w.uint(2, 26)
            w.message(3) { acc in
                acc.message(31) { m in
                    m.bytes(1, deviceRandom)
                    m.bytes(2, WearCrypto.hmac(key: k.deviceKey, input: devPlusApp))
                }
            }
        }
        let confirm = try auth.onDeviceVerify(reply)
        let cEnv = try Proto.decode(confirm)
        let cAcc = try Proto.decode(Proto.bytes(cEnv, 3)!)
        let c32 = try Proto.decode(Proto.bytes(cAcc, 32)!)
        var nonce = k.appIv
        nonce.append(Data(repeating: 0, count: 8))
        let companion = try WearCrypto.ccmDecrypt(key: k.appKey, nonce: nonce, ciphertext: Proto.bytes(c32, 2)!)
        let fields = try Proto.decode(companion)
        XCTAssertEqual(Proto.scalar(fields, 1), 1)
        XCTAssertEqual(Proto.scalar(fields, 4), Int64(0xFFFF_FFFF))
        XCTAssertEqual(String(data: Proto.bytes(fields, 3) ?? Data(), encoding: .utf8), "iPhone")
    }

    func testWrongTokenRejected() {
        let auth = WearAuth(token: Data([0x01]), phoneModel: "Test", sdkInt: 34)
        _ = auth.appVerify()
        let reply = Proto.encode { w in
            w.uint(1, 1)
            w.uint(2, 26)
            w.message(3) { accW in
                accW.message(31) { m in
                    m.bytes(1, Data(repeating: 0, count: 16))
                    m.bytes(2, Data(repeating: 0, count: 32))
                }
            }
        }
        XCTAssertThrowsError(try auth.onDeviceVerify(reply))
    }
}
